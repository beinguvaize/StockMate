#!/bin/sh
# 20270261 on a throwaway local Postgres 17, never on Supabase: the first sales
# of a product with no balance row, made at the same moment.
#
# process_sale and dispatch_sale are production's bodies, built the way the
# migrations built them (20270120, 20270141, then 20270170, 176 and 184 with their md5 checks
# of the body; 20270192, 20270195 with its md5 check), then 20270209. The tables hold
# only the columns those touch.
#
#   1. the fault: 8 tills, each product's first sale 8 times at once
#   2. the migration: one line and the guard in each, the cost part's md5 the same, grants
#      kept, run twice, stops on a row filed under another shop or a third key
#   3. 400 made-up sales and dispatches one after another: every row they write
#      is the same before and after (stock, movements, batches, cost)
#   4. the race again: no failure, every unit is off the shelf, once
#   5. the guard: a balance row under another shop, or none, stops the bill and
#      nothing is written, for a sale and a dispatch; a service still sells
#   6. sales and dispatches mixed over the same shelf: stock = start - movements
#   7. undone: both bodies as they were
#
#   supabase/tests/first_sales_at_once_local.sh
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54361).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PG_TEST_PORT:-54361}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG="$HERE/../migrations"
REF="$HERE/../reference/prod-functions"
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17 at $BIN" >&2; exit 2; }
DIR=$(mktemp -d "${TMPDIR:-/tmp}/firstsale.XXXXXX")
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale=C >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w \
  -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off -c TimeZone=UTC" start >/dev/null
PSQL="$BIN/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d postgres"
die() { echo "FAIL $*" >&2; exit 1; }

$PSQL <<'SQL'
SET client_min_messages = warning;
CREATE ROLE anon NOLOGIN;  CREATE ROLE authenticated NOLOGIN;  CREATE ROLE service_role NOLOGIN;
CREATE FUNCTION public.current_tenant_id() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000b1'::uuid $$;
CREATE FUNCTION public.is_global_admin() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT false $$;
CREATE FUNCTION public.is_restoring() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT false $$;
CREATE TABLE users (id text PRIMARY KEY, tenant_id uuid, roles text[]);
CREATE TABLE clients (id text PRIMARY KEY, tenant_id uuid, name text, credit_limit numeric, outstanding_balance numeric, deleted_at timestamptz);
CREATE TABLE business_profile (tenant_id uuid, block_negative_stock boolean);
CREATE TABLE products (id text PRIMARY KEY, tenant_id uuid, name text, "costPrice" numeric, stock numeric DEFAULT 0, product_type text);
CREATE TABLE inventory_locations (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid, name text, type text, reference_id text, created_at timestamptz DEFAULT now());
CREATE TABLE inventory_balances (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), location_id uuid, product_id text, tenant_id uuid,
  quantity double precision DEFAULT 0, updated_at timestamptz DEFAULT now());
ALTER TABLE inventory_balances ADD CONSTRAINT inventory_balances_location_id_product_id_tenant_id_key UNIQUE (location_id, product_id, tenant_id);
ALTER TABLE inventory_balances ADD CONSTRAINT uq_inventory_balances_product_location UNIQUE (product_id, location_id);
CREATE TABLE movement_log (id text PRIMARY KEY, date text, product_id text, product_name text, type text, quantity numeric, reason text, user_id text, tenant_id uuid);
CREATE TABLE product_batches (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), product_id text, tenant_id uuid, unit_cost numeric, qty_remaining numeric,
  received_date date, expiry_date date, created_at timestamptz DEFAULT clock_timestamp(), updated_at timestamptz, deleted_at timestamptz);
CREATE TABLE sales (id text PRIMARY KEY, tenant_id uuid, "shopId" text, items jsonb, "totalAmount" numeric, "paymentMethod" text, "paymentStatus" text, "paidAmount" numeric,
  date text, "bookedBy" text, sale_type text, route_id text, delivery_method text, fulfillment_status text, source_app text, location_id uuid,
  discount numeric, sold_at timestamptz, "totalCogs" numeric, "vehicleId" text, bill_no text, gst_after_discount boolean, voided_at timestamptz, deleted_at timestamptz);
CREATE TABLE sale_items (sale_id text CONSTRAINT sale_items_sale_id_fkey REFERENCES sales(id) DEFERRABLE);
CREATE FUNCTION write_sale_lines(text, uuid, jsonb) RETURNS void LANGUAGE sql AS '';  -- the bill's lines: no stock in them
CREATE TABLE sale_batch_consumption (id uuid, tenant_id uuid, sale_id text, product_id text, batch_id uuid, qty_taken numeric, unit_cost numeric);
-- what 20270192 replaced: only its signature and grants matter here
CREATE FUNCTION dispatch_sale(p_sale_id text, p_user_id uuid DEFAULT NULL::uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER AS 'BEGIN END';
REVOKE ALL ON FUNCTION dispatch_sale(text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION dispatch_sale(text, uuid) TO authenticated, service_role;
SQL

# production's bodies out of the migrations that made them
{ sed -n '/^CREATE FUNCTION public\.process_sale(/,/^\$function\$/p' "$MIG/20270120_device_bill_series.sql"; echo ';'
  # 20270141's one line; 20270170 checks the md5 of the result
  echo "DO \$x\$ DECLARE d text := pg_get_functiondef('public.process_sale'::regproc); BEGIN
    EXECUTE replace(d, 'IF p_tenant_id <> public.current_tenant_id() AND', 'IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND'); END \$x\$;"
  echo 'DO $patch$ DECLARE v_old regprocedure; v_def text; a text; b text; n int; BEGIN'
  sed -n '/^  -* process_sale$/,/^  -* edit_sale$/p' "$MIG/20270170_gst_after_order_discount.sql"
  echo 'END $patch$;'
  sed -n '/^-- 1\. process_sale$/,/^-- 2\. edit_sale$/p' "$MIG/20270176_invoice_for_paid_named_bills.sql"
  sed -n '/^DO \$p\$/,/^\$p\$;/{p;/^\$p\$;/q;}' "$MIG/20270184_till_sales.sql"
  sed -n '/^CREATE OR REPLACE FUNCTION public\.dispatch_sale(/,/^\$function\$/p' "$MIG/20270192_dispatch_costs_the_bill.sql"; echo ';'
  cat "$MIG/20270195_dispatch_blocks_negative_stock.sql" "$MIG/20270209_tighten_caller_check_on_sale_functions.sql"
} > "$DIR/bodies.sql"
$PSQL -f "$DIR/bodies.sql" 2> "$DIR/bodies.log" || die "0. $(cat "$DIR/bodies.log")"
{ cat "$REF/sync_product_stock_sum.sql"; echo ';'; } | $PSQL

$PSQL <<'SQL'
CREATE TRIGGER trg_sync_product_stock AFTER INSERT OR DELETE OR UPDATE OF quantity ON inventory_balances FOR EACH ROW EXECUTE FUNCTION sync_product_stock_sum();
CREATE FUNCTION t() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000b1'::uuid $$;
CREATE FUNCTION u() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000aa'::uuid $$;
CREATE FUNCTION w() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000c1'::uuid $$;
CREATE FUNCTION van() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000c2'::uuid $$;
INSERT INTO users VALUES (u()::text, t(), '{OWNER}');
INSERT INTO inventory_locations VALUES (w(), t(), 'Main', 'WAREHOUSE', NULL, '2026-01-01'), (van(), t(), 'Van', 'VEHICLE', 'V1', '2026-02-01');
CREATE FUNCTION sale(p_id text, p_items jsonb, p_how text DEFAULT 'PICKUP', p_loc uuid DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  SELECT process_sale(p_id, p_items => p_items, p_total_amount => 100, p_date => '2026-12-05', p_user_id => u(), p_location_id => p_loc, p_tenant_id => t(), p_delivery_method => p_how) $$;

-- the race: 8 clients, products R1, R2, ... each sold (or dispatched) 8 times in a row
CREATE SEQUENCE turn;  CREATE TABLE failed (what text);
CREATE FUNCTION one_turn(p_how text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE n bigint := nextval('turn'); p text := 'R' || (n / 8); BEGIN
  IF p_how = 'dispatch' THEN PERFORM dispatch_sale('D' || n, u());
  ELSE PERFORM sale('S' || n, jsonb_build_array(jsonb_build_object('id', p, 'quantity', 1, 'name', p))); END IF;
EXCEPTION WHEN unique_violation THEN INSERT INTO failed VALUES (SQLERRM);
END $$;
CREATE PROCEDURE set_race(p_how text) LANGUAGE plpgsql AS $$ BEGIN
  TRUNCATE sales, sale_items, sale_batch_consumption, movement_log, product_batches, inventory_balances, products, failed;
  INSERT INTO products (id, tenant_id, name, "costPrice", stock) SELECT 'R' || i, t(), 'R' || i, 10, 0 FROM generate_series(0, 1000) i;
  INSERT INTO product_batches (product_id, tenant_id, unit_cost, qty_remaining, received_date) SELECT 'R' || i, t(), 8, 100, '2026-11-01' FROM generate_series(0, 1000) i;
  IF p_how = 'dispatch' THEN
    PERFORM sale('D' || n, jsonb_build_array(jsonb_build_object('id', 'R' || (n / 8), 'quantity', 1, 'name', 'x')), 'DELIVERY') FROM generate_series(8, 8007) n; END IF;
  ALTER SEQUENCE turn RESTART 8;
END $$;
SQL
race() { # how
  $PSQL -c "CALL set_race('$1')" -c "VACUUM ANALYZE"
  echo "SELECT one_turn('$1');" > "$DIR/turn.sql"
  "$BIN/pgbench" -n -c 8 -j 4 -t 1000 -f "$DIR/turn.sql" -h 127.0.0.1 -p "$PORT" -U postgres postgres > "$DIR/bench" 2>&1 || die "race: $(tail -5 "$DIR/bench")"
  $PSQL -c "SELECT count(*) FROM failed"
}
SUMS="SELECT concat_ws(' ', count(*), sum((SELECT count(*) FROM movement_log m WHERE m.product_id = p.id AND type = 'OUT')),
        sum((SELECT 100 - sum(qty_remaining) FROM product_batches b WHERE b.product_id = p.id)),
        (SELECT sum(\"totalCogs\") FROM sales), (SELECT count(*) FROM inventory_balances)) FROM products p WHERE id <> 'R0'"

F1=0; F2=0; i=0
while [ $i -lt 6 ] && { [ "$F1" = 0 ] || [ "$F2" = 0 ]; }; do
  [ "$F1" != 0 ] || F1=$(race sale);  [ "$F2" != 0 ] || F2=$(race dispatch);  i=$((i + 1))
done
[ "$F1" != 0 ] && [ "$F2" != 0 ] || die "1. the fault did not show (sales $F1, dispatches $F2 of 8,000)"
$PSQL -c "SELECT 1 FROM failed WHERE what !~ 'inventory_balances'" | grep -q . && die "1. another key failed"
echo "ok 1  before: of 8,000 first sales by 8 tills $F1 failed with a duplicate key; of 8,000 dispatches $F2"

# one fixed list of 400 sales and dispatches, and every row it writes
cat > "$DIR/run.sql" <<'SQL'
TRUNCATE sales, sale_items, sale_batch_consumption, movement_log, product_batches, inventory_balances, products;
SELECT setseed(0.261);
INSERT INTO products (id, tenant_id, name, "costPrice", stock) SELECT 'P' || i, t(), 'P' || i, round((random() * 90 + 1)::numeric, 2), 0 FROM generate_series(1, 60) i;
INSERT INTO product_batches (product_id, tenant_id, unit_cost, qty_remaining, received_date, expiry_date)
  SELECT 'P' || (1 + i % 45), t(), round((random() * 90)::numeric, 4), round((random() * 30)::numeric, 3), date '2026-10-01' + (random() * 30)::int, CASE WHEN i % 3 = 0 THEN date '2027-01-01' + i END FROM generate_series(1, 90) i;
INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity) SELECT w(), 'P' || i, t(), round((random() * 80)::numeric, 2) FROM generate_series(1, 30) i;
DO $$ DECLARE items jsonb; how text; BEGIN
  FOR n IN 1..400 LOOP
    SELECT jsonb_agg(jsonb_build_object('id', 'P' || (1 + (random() * 59)::int), 'quantity', round((random() * 9)::numeric, 3), 'name', 'x')) INTO items FROM generate_series(1, 1 + (random() * 3)::int);
    how := CASE WHEN n % 4 = 0 THEN 'DELIVERY' ELSE 'PICKUP' END;
    PERFORM sale('N' || n, items, how, CASE WHEN n % 5 = 0 THEN van() END);
    IF how = 'DELIVERY' AND n % 8 = 0 THEN PERFORM dispatch_sale('N' || n, u()); PERFORM dispatch_sale('N' || n, u()); END IF;
  END LOOP;
END $$;
SELECT 'sale', id, fulfillment_status, sale_type, "totalCogs", "paidAmount" FROM sales ORDER BY id;
SELECT 'product', id, stock, "costPrice" FROM products ORDER BY id;
SELECT 'balance', location_id, product_id, quantity FROM inventory_balances ORDER BY 2, 3;
SELECT 'move', product_id, type, quantity, reason FROM movement_log ORDER BY 2, 5, 4;
SELECT 'batch', product_id, unit_cost, qty_remaining FROM product_batches ORDER BY 2, 3;
SELECT 'taken', c.sale_id, c.product_id, c.qty_taken, c.unit_cost FROM sale_batch_consumption c ORDER BY 2, 3, 4, 5;
SQL
$PSQL -f "$DIR/run.sql" > "$DIR/before"
[ "$(grep -c '^taken' "$DIR/before")" -gt 200 ] || die "3. too few batches taken to prove anything"

DEFS="SELECT string_agg(pg_get_functiondef(oid) || proacl::text, E'\n' ORDER BY proname) FROM pg_proc WHERE proname IN ('process_sale', 'dispatch_sale')"
M="$MIG/20270261_first_sales_at_once.sql"
$PSQL -c "$DEFS" > "$DIR/defs0"
refused() { $PSQL -1 $1 -f "$M" > "$DIR/err" 2>&1 && die "2. it ran: $2"; grep -q "$2" "$DIR/err" || die "2. $(cat "$DIR/err")"; }
$PSQL -c "INSERT INTO inventory_balances (location_id, product_id, tenant_id) VALUES (van(), 'P60', gen_random_uuid()) ON CONFLICT (product_id, location_id) DO UPDATE SET tenant_id = EXCLUDED.tenant_id"
refused "" 'filed under another shop'
$PSQL -c "DELETE FROM inventory_balances WHERE product_id = 'P60'" -c "CREATE UNIQUE INDEX third ON inventory_balances (product_id, location_id, quantity)"
refused "" 'has 3 unique keys'
$PSQL -c "DROP INDEX third"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs0" || die "2. a refused run changed something"
$PSQL -1 -f "$M" 2> "$DIR/notes"; grep 'one line changed' "$DIR/notes" | sed 's/.*NOTICE: */      /'
[ "$(grep -c 'one line changed' "$DIR/notes")" = 2 ] || die "2. $(cat "$DIR/notes")"
$PSQL -c "$DEFS" > "$DIR/defs1"
[ "$(diff "$DIR/defs0" "$DIR/defs1" | grep '^[<>]' | sed 's/^\([<>]\) */\1 /' | sort | uniq -c | sed 's/^ *//')" = "2 < ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;
$({ echo '> ON CONFLICT DO NOTHING;'; sed -n '/c_guard constant/,/\$guard\$;/p' "$M" | sed '1d; s/\$guard\$;//; s/^ */> /'; } | sort | sed 's/^/2 /')" ] || die "2. $(diff "$DIR/defs0" "$DIR/defs1")"
$PSQL -1 -f "$M" 2>/dev/null; $PSQL -c "$DEFS" | cmp -s - "$DIR/defs1" || die "2. the second run changed something"
echo "ok 2  one line and the guard in each function and nothing else, grants kept; run twice; stops on a row of another shop and on a third key"

$PSQL -f "$DIR/run.sql" > "$DIR/after"
cmp "$DIR/before" "$DIR/after" || die "3. $(diff "$DIR/before" "$DIR/after" | head)"
echo "ok 3  400 sales and dispatches: all $(wc -l < "$DIR/after" | tr -d ' ') rows the same before and after"

for how in sale dispatch; do for n in 1 2 3; do
  F=$(race $how); [ "$F" = 0 ] || die "4. $how: $F still fail: $($PSQL -c 'SELECT DISTINCT what FROM failed')"
  [ "$($PSQL -c "$SUMS")" = "1000 8000 8000 64000 1000" ] || die "4. $how: $($PSQL -c "$SUMS")"
done; done
# and with stock already on the shelf, the units come off once each
echo "SELECT one_turn('sale');" > "$DIR/turn.sql"
$PSQL -c "CALL set_race('sale')" -c "INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity) SELECT w(), id, t(), 100 FROM products"
"$BIN/pgbench" -n -c 8 -j 4 -t 1000 -f "$DIR/turn.sql" -h 127.0.0.1 -p "$PORT" -U postgres postgres > "$DIR/bench" 2>&1 || die "4. $(tail -5 "$DIR/bench")"
[ "$($PSQL -c "SELECT count(*) FROM products WHERE stock = 92 AND id <> 'R0'")" = 1000 ] || die "4. units not taken once each"
echo "ok 4  after: 3 x 8,000 first sales and 3 x 8,000 dispatches at once, none failed; every movement, batch and cost there once"

# the guard: P1's row at the warehouse filed under another shop, or none
STATE="SELECT (SELECT count(*) FROM sales), (SELECT count(*) FROM movement_log), (SELECT count(*) FROM sale_batch_consumption), (SELECT sum(qty_remaining) FROM product_batches), (SELECT count(*) FROM sales WHERE fulfillment_status = 'PENDING_DISPATCH')"
$PSQL -f "$DIR/run.sql" > /dev/null
$PSQL -c "SELECT sale('GD', '[{\"id\":\"P2\",\"quantity\":1,\"name\":\"two\"},{\"id\":\"P1\",\"quantity\":1,\"name\":\"one\"}]', 'DELIVERY')" > /dev/null
for whose in "gen_random_uuid()" NULL; do
  $PSQL -c "UPDATE inventory_balances SET tenant_id = $whose WHERE product_id = 'P1' AND location_id = w()"
  $PSQL -c "$STATE" > "$DIR/s0"
  for q in "SELECT sale('G1', '[{\"id\":\"P2\",\"quantity\":1,\"name\":\"two\"},{\"id\":\"P1\",\"quantity\":1,\"name\":\"one\"}]')" "SELECT dispatch_sale('GD', u())"; do
    $PSQL -c "$q" > "$DIR/err" 2>&1 && die "5. it went through: $q"
    grep -q 'stock record of one at this place is filed under another shop' "$DIR/err" || die "5. $(cat "$DIR/err")"
  done
  $PSQL -c "$STATE" | cmp -s - "$DIR/s0" || die "5. a refused bill wrote something"
done
$PSQL -c "UPDATE inventory_balances SET tenant_id = t() WHERE product_id = 'P1'" -c "SELECT sale('G1', '[{\"id\":\"P1\",\"quantity\":1,\"name\":\"one\"}]')" -c "SELECT dispatch_sale('GD', u())" > /dev/null
{ cat "$REF/skip_stock_rows_for_services.sql"; echo ';'; } | $PSQL
$PSQL -c "CREATE TRIGGER trg_skip_service_balance BEFORE INSERT ON inventory_balances FOR EACH ROW EXECUTE FUNCTION skip_stock_rows_for_services()" \
  -c "INSERT INTO products (id, tenant_id, name, \"costPrice\", product_type) VALUES ('SV', t(), 'service', 0, 'SERVICE')" \
  -c "SELECT sale('G2', '[{\"id\":\"SV\",\"quantity\":1,\"name\":\"service\"}]')" > /dev/null
[ "$($PSQL -c "SELECT count(*) FROM inventory_balances WHERE product_id = 'SV'")" = 0 ] || die "5. a service got a balance row"
$PSQL -c "DROP TRIGGER trg_skip_service_balance ON inventory_balances"
echo "ok 5  the guard: a row under another shop or none stops a sale and a dispatch, nothing written; the honest ones and a service go through"

# mixed: 900 products, 4 sales and 4 dispatches of each, 100 on the shelf of every second one
cat > "$DIR/turn.sql" <<'SQL'
SELECT nextval('turn') AS n \gset
SELECT CASE WHEN :n % 2 = 0 THEN sale('S' || :n, jsonb_build_array(jsonb_build_object('id', 'R' || (:n / 8), 'quantity', 1, 'name', 'x'))) END, CASE WHEN :n % 2 = 1 THEN dispatch_sale('D' || :n, u()) END;
SQL
$PSQL -c "CALL set_race('dispatch')" -c "INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity) SELECT w(), id, t(), 100 FROM products WHERE right(id, 1)::int % 2 = 0"
"$BIN/pgbench" -n -c 8 -j 4 -t 900 -f "$DIR/turn.sql" -h 127.0.0.1 -p "$PORT" -U postgres postgres > "$DIR/bench" 2>&1 || die "6. $(tail -5 "$DIR/bench")"
[ "$($PSQL -c "SELECT count(*), sum(quantity) FROM movement_log WHERE type = 'OUT'")" = '7200|7200' ] || die "6. movements"
BAD="SELECT count(*) FROM products p LEFT JOIN inventory_balances b ON b.product_id = p.id WHERE substr(p.id, 2)::int BETWEEN 1 AND 900
  AND (b.quantity IS DISTINCT FROM CASE WHEN right(p.id, 1)::int % 2 = 0 THEN 92 ELSE 0 END OR p.stock <> b.quantity
    OR (SELECT count(*) FROM movement_log m WHERE m.product_id = p.id) <> 8 OR (SELECT sum(qty_remaining) FROM product_batches x WHERE x.product_id = p.id) <> 92)"
[ "$($PSQL -c "$BAD")" = 0 ] || die "6. $($PSQL -c "$BAD") products are off"
echo "ok 6  7,200 sales and dispatches mixed at once: none failed; every bill line moved once, stock = start - movements"

$PSQL -1 -f "$HERE/first_sales_at_once_undo.sql"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs0" || die "7. undo is not exact"
echo "ok 7  undone exactly"
echo "ALL OK"
