#!/bin/sh
# 20270262 on a throwaway local Postgres 17, never on Supabase: stock moved at the
# same moment. The eight functions are production's bodies, built the way the
# migrations built them and compared with the md5 list in 20270205; the tables are
# supabase/reference/prod-tables.json with their keys.
#
#   1. the faults: 8 calls at once on a product's first row, in each of the five
#      functions; two products named in either order; 500 products in one transaction
#   2. the migration: wants 20270261 first, run twice, grants kept
#   3. 3,000 made-up sales, dispatches, edits, returns, voids, moves and counts one
#      after another: every row and every answer is the same before and after
#   4. the races again: nothing fails, every unit counted once
#   5. an edit onto a row filed under another shop is refused, nothing written
#   6. undone: the bodies as they were
#
#   supabase/tests/first_stock_at_once_local.sh     (about 3 minutes)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54363).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PG_TEST_PORT:-54363}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG="$HERE/../migrations"
REF="$HERE/../reference"
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17 at $BIN" >&2; exit 2; }
DIR=$(mktemp -d "${TMPDIR:-/tmp}/firststock.XXXXXX")
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale=C >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w \
  -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off -c autovacuum=off -c TimeZone=UTC -c deadlock_timeout=10ms" start >/dev/null
PSQL="$BIN/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d postgres"
die() { echo "FAIL $*" >&2; exit 1; }

# def NAME FILE: a function's definition in a migration;  block N FILE: its Nth DO block
def() { awk -v n="public.$1(" '
    !done && /^CREATE (OR REPLACE )?FUNCTION/ && index($0, n) { on = 1 }
    on { print; if ($0 ~ /^\$(function|fn)\$;?$/) { on = 0; done = 1; print ";" } }' "$MIG"/$2; }
block() { awk -v want="$1" '
    !on && /^DO \$[a-z_]*\$/ { n++; tag = $2; on = 1 }
    on && n == want { print }
    on && index($0, tag ";") { on = 0 }' "$MIG"/$2; }
ref() { for f in "$@"; do cat "$REF/prod-functions/$f.sql"; echo ';'; done; }

# the tables as production has them (their keys and defaults, no link to tables that are not here)
$PSQL -v j="$(cat "$REF/prod-tables.json")" <<'SQL'
SET client_min_messages = warning;
CREATE ROLE anon NOLOGIN;  CREATE ROLE authenticated NOLOGIN;  CREATE ROLE service_role NOLOGIN;
CREATE SCHEMA auth;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000aa'::uuid $$;
CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$ SELECT NULL::text $$;
CREATE FUNCTION public.current_tenant_id() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000b1'::uuid $$;
CREATE FUNCTION public.is_global_admin() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT false $$;
CREATE TEMP TABLE j AS SELECT :'j'::jsonb -> 'tables' AS t;
DO $$
DECLARE k text; r record;
  c_here constant text[] := '{users,clients,business_profile,products,inventory_locations,inventory_balances,movement_log,product_batches,sales,sale_items,sale_item_serials,sale_batch_consumption,sales_returns,sales_return_items,invoices,processed_ops,vehicle_stock_movements}';
BEGIN
  FOREACH k IN ARRAY c_here LOOP
    EXECUTE (SELECT format('CREATE TABLE public.%I (%s)', k, string_agg(format('%I %s %s %s', c ->> 'name', replace(c ->> 'type', 'ARRAY', 'text[]'),
        CASE WHEN c ->> 'name' = 'line_total' THEN 'GENERATED ALWAYS AS (quantity * rate) STORED'
             WHEN c ->> 'default' ~ 'nextval|current_tenant' THEN '' ELSE 'DEFAULT ' || (c ->> 'default') END,
        CASE WHEN NOT (c ->> 'nullable')::boolean THEN 'NOT NULL' END), ', ' ORDER BY o))
      FROM j, jsonb_array_elements(t -> k -> 'columns') WITH ORDINALITY x(c, o));
  END LOOP;
  FOR r IN SELECT x.k, c ->> 'name' AS name, c ->> 'def' AS def FROM j, unnest(c_here) x(k), jsonb_array_elements(t -> x.k -> 'constraints') c
            WHERE c ->> 'kind' IN ('primary key', 'unique') OR c ->> 'name' IN ('sale_items_sale_id_fkey', 'sales_return_items_return_id_fkey', 'sale_items_product_id_fkey')
            ORDER BY c ->> 'kind' = 'foreign key', x.k, c ->> 'name' LOOP
    EXECUTE format('ALTER TABLE public.%I ADD CONSTRAINT %I %s', r.k, r.name, r.def);
  END LOOP;
END $$;
-- added after those definitions were read
ALTER TABLE sales ADD COLUMN IF NOT EXISTS gst_after_discount boolean, ADD COLUMN IF NOT EXISTS bill_no text, ADD COLUMN IF NOT EXISTS receipt_paid numeric NOT NULL DEFAULT 0;
ALTER TABLE sales_return_items ADD COLUMN IF NOT EXISTS discount_share numeric;
ALTER TABLE sales_returns ADD COLUMN restock_location_id uuid, ADD COLUMN added_batches jsonb, ADD COLUMN refund_amount numeric, ADD COLUMN refund_mode text;
CREATE FUNCTION _client_refund_insert(text, uuid, text, text, numeric, text, date, text, text, text) RETURNS void LANGUAGE sql AS '';   -- no refund is given here
CREATE TABLE client_refunds (return_id text, tenant_id uuid, deleted_at timestamptz);
CREATE TABLE appointments (sale_id text, status text, tenant_id uuid);
CREATE TABLE vehicles (id text, tenant_id uuid, deleted_at timestamptz);
CREATE TABLE routes (id text, tenant_id uuid, status text, deleted_at timestamptz);
SQL

# production's bodies, out of the files that made them; most of these check the md5 of what they change
ONE="IF p_tenant_id <> public.current_tenant_id() AND"
CHECKED="IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND"
same_shop() { echo "DO \$x\$ DECLARE d text := pg_get_functiondef('public.$1'::regproc); BEGIN EXECUTE replace(d, '$ONE', '$CHECKED'); END \$x\$;"; }   # 20270141's one line
closed() { echo "REVOKE ALL ON FUNCTION public.$1 FROM PUBLIC, anon; GRANT EXECUTE ON FUNCTION public.$1 TO authenticated, service_role;"; }
{ echo 'SET client_min_messages = warning;'
  [ ! -f "$REF/prod-functions/sale_order_discount_shares.sql" ] || ref sale_order_discount_shares   # the recorded write_sales_return_lines calls it since #699
  ref is_restoring sync_product_stock_sum skip_stock_rows_for_services write_sale_lines write_sales_return_lines recompute_product_cost resolve_adjustment_cost \
      tg_product_batches_classify tg_product_batches_log_movement adjust_inventory_atomic
  def process_sale 20270120_device_bill_series.sql
  def edit_sale 20270107_edit_sale_costs_like_process_sale.sql
  def transfer_inventory_atomic 20261014_transfer_stock_between_locations.sql
  def void_sale 20270161_void_restores_only_unreturned.sql
  def unvoid_sale 20270161_void_restores_only_unreturned.sql
  def process_sales_return 20270161_void_restores_only_unreturned.sql
  for f in process_sale edit_sale transfer_inventory_atomic adjust_inventory_atomic; do same_shop $f; done
  closed process_sales_return; closed adjust_inventory_atomic; closed transfer_inventory_atomic; closed void_sale; closed unvoid_sale
  echo 'DO $patch$ DECLARE v_old regprocedure; v_def text; a text; b text; n int; BEGIN'
  sed -n '/^  -* process_sale$/,/^END$/p' "$MIG/20270170_gst_after_order_discount.sql" | sed '$d'
  echo 'END $patch$;'
  def sales_return_refund_total 20270171_gst_discount_followups.sql;  block 4 20270171_gst_discount_followups.sql
  block 1 20270176_invoice_for_paid_named_bills.sql;  block 2 20270176_invoice_for_paid_named_bills.sql
  block 1 20270179_unvoid_restores_invoice_status_edit_sale_discount.sql
  block 2 20270184_till_sales.sql
  block 1 20270189_return_with_refund.sql;  block 3 20270189_return_with_refund.sql
  block 1 20270191_return_qty_limit.sql
  echo "CREATE FUNCTION dispatch_sale(p_sale_id text, p_user_id uuid DEFAULT NULL::uuid) RETURNS void LANGUAGE plpgsql SECURITY DEFINER AS 'BEGIN END';"
  closed dispatch_sale
  def dispatch_sale 20270192_dispatch_costs_the_bill.sql
  block 2 20270192_dispatch_costs_the_bill.sql
  block 1 20270193_return_before_dispatch.sql
  block 1 20270194_return_restocks_bill_location.sql
  cat "$MIG/20270195_dispatch_blocks_negative_stock.sql"
  block 1 20270196_return_undo_retires_batch.sql
  block 1 20270198_return_goes_back_on_the_van.sql
} > "$DIR/bodies.sql"
$PSQL -f "$DIR/bodies.sql" 2> "$DIR/bodies.log" || die "0. $(cat "$DIR/bodies.log")"
# the md5 of each on production, as 20270205 lists them; that migration fixed their search_path
grep -E "public\.(adjust_inventory_atomic|edit_sale|dispatch_sale|process_sales_return|unvoid_sale|sync_product_stock_sum)\(" "$MIG/20270205_definer_functions_fixed_search_path.sql" |
  sed -n "s/^ *('public\.\([a-z_]*\)(.*', '\([0-9a-f]\{32\}\)', .*/\1|\2/p" | sort > "$DIR/want"
$PSQL -c "SELECT proname, md5(prosrc) FROM pg_proc WHERE proname IN ('adjust_inventory_atomic', 'edit_sale', 'dispatch_sale', 'process_sales_return', 'unvoid_sale', 'sync_product_stock_sum') ORDER BY 1" > "$DIR/have"
[ "$(wc -l < "$DIR/want")" -eq 6 ] && cmp -s "$DIR/want" "$DIR/have" || die "0. not production's bodies: $(diff "$DIR/want" "$DIR/have")"
for f in adjust_inventory_atomic edit_sale dispatch_sale process_sales_return unvoid_sale; do $PSQL -c "ALTER FUNCTION $f SET search_path = public"; done
$PSQL -f "$MIG/20270209_tighten_caller_check_on_sale_functions.sql" 2> "$DIR/err" || die "0. $(cat "$DIR/err")"
$PSQL -f "$MIG/20270236_credit_bill_paid_is_replay_owned.sql" 2> "$DIR/err" || die "0. $(cat "$DIR/err")"
$PSQL <<'SQL'
CREATE TRIGGER trg_skip_service_balance BEFORE INSERT ON inventory_balances FOR EACH ROW EXECUTE FUNCTION skip_stock_rows_for_services();
CREATE TRIGGER trg_sync_product_stock AFTER INSERT OR DELETE OR UPDATE ON inventory_balances FOR EACH ROW EXECUTE FUNCTION sync_product_stock_sum();
CREATE TRIGGER trg_skip_service_movement BEFORE INSERT ON movement_log FOR EACH ROW EXECUTE FUNCTION skip_stock_rows_for_services();
CREATE TRIGGER trg_product_batches_classify BEFORE INSERT ON product_batches FOR EACH ROW EXECUTE FUNCTION tg_product_batches_classify();
CREATE TRIGGER trg_product_batches_log_movement AFTER INSERT ON product_batches FOR EACH ROW EXECUTE FUNCTION tg_product_batches_log_movement();
CREATE FUNCTION t() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000b1'::uuid $$;
CREATE FUNCTION u() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000aa'::uuid $$;
CREATE FUNCTION w() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000c1'::uuid $$;
CREATE FUNCTION van() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000c2'::uuid $$;
INSERT INTO users (id, tenant_id, roles) VALUES (u()::text, t(), '{OWNER}');
INSERT INTO inventory_locations (id, tenant_id, name, type, reference_id, created_at) VALUES
  (w(), t(), 'Main', 'WAREHOUSE', NULL, '2026-01-01'), (van(), t(), 'Van', 'VEHICLE', 'V1', '2026-02-01');
CREATE FUNCTION shelf(n bigint) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT ('00000000-0000-0000-0000-0000000000d' || n)::uuid $$;
INSERT INTO inventory_locations (id, tenant_id, name, type) SELECT shelf(n), t(), 'Shelf ' || n, 'WAREHOUSE' FROM generate_series(0, 7) n;
CREATE FUNCTION li(p text, q numeric DEFAULT 1) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$ SELECT jsonb_build_object('id', p, 'quantity', q, 'name', p) $$;
CREATE FUNCTION sale(p_id text, p_items jsonb, p_how text DEFAULT 'PICKUP', p_loc uuid DEFAULT NULL, p_route text DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  SELECT process_sale(p_id, p_items => p_items, p_total_amount => 100, p_date => '2026-12-05', p_user_id => u(), p_location_id => p_loc, p_route_id => p_route, p_tenant_id => t(), p_delivery_method => p_how) $$;
CREATE FUNCTION edit(p_id text, p_items jsonb) RETURNS void LANGUAGE sql AS $$ SELECT edit_sale(p_id, p_items, 100, p_user_id => u(), p_tenant_id => t()) $$;
CREATE FUNCTION ret(p_id text, p_sale text, p_items jsonb) RETURNS void LANGUAGE sql AS $$
  SELECT process_sales_return(p_id, t(), p_sale, NULL, NULL, NULL, p_items, 1, 'r', '2026-12-06') $$;
CREATE FUNCTION wipe() RETURNS void LANGUAGE sql AS $$
  TRUNCATE sales, sale_items, sale_item_serials, sale_batch_consumption, movement_log, product_batches, inventory_balances, products, invoices, sales_returns, sales_return_items, processed_ops, vehicle_stock_movements, routes $$;

-- (batches are put in as purchases: the trigger that logs a movement stands aside for those)
-- the races: 8 clients; product R<n/8> gets its first row at the place from 8 calls in a row
CREATE INDEX ON sale_items (sale_id);  CREATE INDEX ON sale_batch_consumption (sale_id);  CREATE INDEX ON invoices (sale_id);  CREATE INDEX ON sales_returns (sale_id);
CREATE INDEX ON sales_return_items (return_id);  CREATE INDEX ON product_batches (product_id);  CREATE INDEX ON movement_log (product_id);
CREATE SEQUENCE turn;  CREATE TABLE failed (code text, what text);
CREATE FUNCTION one_turn(p_what text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE n bigint := nextval('turn'); p text := 'R' || (n / 8); BEGIN
  WHILE (SELECT last_value FROM turn) < n / 8 * 8 + 7 LOOP PERFORM pg_sleep(0);  EXIT WHEN clock_timestamp() > now() + interval '2 seconds';  END LOOP;   -- all 8 start together
  CASE p_what
    WHEN 'edit_sale' THEN PERFORM edit('B' || n, jsonb_build_array(li(p)));
    WHEN 'unvoid_sale' THEN PERFORM unvoid_sale('B' || n, NULL, u());
    WHEN 'transfer_inventory_atomic' THEN PERFORM transfer_inventory_atomic(p, shelf(n % 8), w(), 1, t(), u()::text);
    WHEN 'adjust_inventory_atomic' THEN PERFORM adjust_inventory_atomic(p, w(), 1, 'count', 'x', t());
    WHEN 'process_sales_return' THEN PERFORM ret('RT' || n, 'B' || n, jsonb_build_array(li(p)));
  END CASE;
EXCEPTION WHEN unique_violation OR deadlock_detected THEN INSERT INTO failed VALUES (SQLSTATE, SQLERRM);
END $$;
CREATE PROCEDURE set_race(p_what text) LANGUAGE plpgsql AS $$ BEGIN
  PERFORM wipe();  TRUNCATE failed;
  INSERT INTO products (id, tenant_id, name, "costPrice", stock) SELECT 'R' || i, t(), 'R' || i, 10, 0 FROM generate_series(0, 500) i;
  INSERT INTO products (id, tenant_id, name, "costPrice", stock) SELECT 'Z' || i, t(), 'Z', 10, 0 FROM generate_series(0, 7) i;
  INSERT INTO routes VALUES ('RO', t(), 'RECONCILED', NULL);
  INSERT INTO product_batches (product_id, tenant_id, unit_cost, qty_received, qty_remaining, received_date, origin) SELECT 'R' || i, t(), 8, 1, 1, '2026-11-01', 'PURCHASE' FROM generate_series(0, 500) i, generate_series(1, 8);   -- each bill takes its own batch
  IF p_what = 'edit_sale' THEN   -- 8 bills of 8 other products, edited to a product with no row yet
    PERFORM sale('B' || n, jsonb_build_array(li('Z' || n % 8))) FROM generate_series(8, 4007) n;
  ELSIF p_what = 'unvoid_sale' THEN
    PERFORM sale('B' || n, jsonb_build_array(li('R' || (n / 8)))) FROM generate_series(8, 4007) n;
    PERFORM void_sale('B' || n, 'x', u()) FROM generate_series(8, 4007) n;
  ELSIF p_what = 'transfer_inventory_atomic' THEN
    INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity) SELECT shelf(l), 'R' || i, t(), 50 FROM generate_series(0, 500) i, generate_series(0, 7) l;
  ELSIF p_what = 'process_sales_return' THEN   -- van bills of a closed trip: the goods come back to the warehouse
    PERFORM sale('B' || n, jsonb_build_array(li('R' || (n / 8))), 'PICKUP', van(), 'RO') FROM generate_series(8, 4007) n;
  END IF;
  ALTER SEQUENCE turn RESTART 8;
END $$;
SQL
bench() { "$BIN/pgbench" -n -c 8 -j 4 -t "$1" -f "$DIR/turn.sql" -h 127.0.0.1 -p "$PORT" -U postgres postgres > "$DIR/bench" 2>&1 || die "race: $(grep -m3 -i error "$DIR/bench")"; }
race() {
  $PSQL -c "CALL set_race('$1')" -c "VACUUM ANALYZE"
  echo "SELECT one_turn('$1');" > "$DIR/turn.sql"; bench 500
  $PSQL -c "SELECT count(*) FROM failed"
}

# ---- 1. what fails on production's bodies
FNS="'adjust_inventory_atomic', 'edit_sale', 'process_sales_return', 'process_sale', 'dispatch_sale'"
DEFS="SELECT string_agg(pg_get_functiondef(oid) || proacl::text, E'\n' ORDER BY proname) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ($FNS, 'transfer_inventory_atomic', 'unvoid_sale', 'tg_product_batches_log_movement')"
$PSQL -c "$DEFS" > "$DIR/defs0"
for f in adjust_inventory_atomic edit_sale process_sales_return; do
  F=0; i=0; while [ "$F" = 0 ] && [ $i -lt 6 ]; do race $f > /dev/null; F=$($PSQL -c "SELECT count(*) FROM failed WHERE code = '23505'"); i=$((i + 1)); done
  [ "$F" != 0 ] || die "1. $f: the fault did not show"
  # today's edit_sale can, rarely, also end in a deadlock with another edit; section 4 wants none
  [ "$($PSQL -c "SELECT count(*) FROM failed WHERE NOT (code = '23505' AND what ~ 'inventory_balances|movement_log') AND NOT (code = '40P01' AND '$f' = 'edit_sale')")" = 0 ] || die "1. $f: another failure: $($PSQL -c "SELECT count(*), code, min(what) FROM failed GROUP BY code ORDER BY code" | tr "\n" " ")"
  echo "ok 1  before: $f, 4,000 calls, 8 at once on a product's first row: $F fail with a duplicate key"
done
for f in unvoid_sale transfer_inventory_atomic; do
  for i in 1 2 3; do F=$(race $f); [ "$F" = 0 ] || die "1. $f fails too ($F): it needs the change"; done
  echo "ok 1  before: $f, 3 x 4,000 calls the same way: none fails, so it is left as it is"
done
# two products, half of the bills name them the other way round; sales here and on the van, and dispatches
opposite() { # shelf stocked?
  $PSQL -c "SELECT wipe()" -c "TRUNCATE failed" -c "ALTER SEQUENCE turn RESTART 8" -c "
    INSERT INTO products (id, tenant_id, name, \"costPrice\", stock) SELECT 'R' || i, t(), 'x', 10, 0 FROM generate_series(0, 501) i;
    INSERT INTO product_batches (product_id, tenant_id, unit_cost, qty_received, qty_remaining, received_date, origin) SELECT 'R' || i, t(), 8, 100, 100, '2026-11-01', 'PURCHASE' FROM generate_series(0, 501) i;
    INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity) SELECT l, 'R' || i, t(), 100 FROM generate_series(0, 501) i, unnest(ARRAY[w(), van()]) l WHERE $1;
    SELECT sale('S' || n, two(n), 'DELIVERY') FROM generate_series(8, 4007) n WHERE n % 4 = 3" > /dev/null
  echo "SELECT opposite_turn();" > "$DIR/turn.sql"; bench 500
  $PSQL -c "SELECT count(*) FROM failed WHERE code = '40P01'"
}
$PSQL <<'SQL'
CREATE FUNCTION two(n bigint) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN n / 2 % 2 = 0 THEN jsonb_build_array(li('R' || n / 8), li('R' || n / 8 + 1)) ELSE jsonb_build_array(li('R' || n / 8 + 1), li('R' || n / 8)) END $$;
CREATE FUNCTION opposite_turn() RETURNS void LANGUAGE plpgsql AS $$
DECLARE n bigint := nextval('turn'); BEGIN
  WHILE (SELECT last_value FROM turn) < n / 8 * 8 + 7 LOOP EXIT WHEN clock_timestamp() > now() + interval '2 seconds'; END LOOP;
  IF n % 4 = 3 THEN PERFORM dispatch_sale('S' || n, u()); ELSE PERFORM sale('S' || n, two(n), 'PICKUP', CASE WHEN n % 4 = 1 THEN van() END); END IF;
EXCEPTION WHEN unique_violation OR deadlock_detected THEN INSERT INTO failed VALUES (SQLSTATE, SQLERRM);
END $$;
CREATE FUNCTION many() RETURNS int LANGUAGE plpgsql AS $$   -- as bulk_add_products: 500 products in one go
DECLARE f int := 0; BEGIN
  FOR k IN 1..60 LOOP
    DELETE FROM movement_log;
    BEGIN PERFORM adjust_inventory_atomic('M' || k || '-' || i, w(), 1, 'Opening', 'x', t()) FROM generate_series(1, 500) i;
    EXCEPTION WHEN unique_violation THEN f := f + 1; END;
  END LOOP; RETURN f; END $$;
CREATE FUNCTION many_batches() RETURNS int LANGUAGE plpgsql AS $$   -- the trigger's ids: 500 products get stock as a batch in one go
DECLARE f int := 0; BEGIN
  FOR k IN 1..60 LOOP
    DELETE FROM movement_log;
    BEGIN INSERT INTO product_batches (product_id, tenant_id, unit_cost, qty_received, qty_remaining, received_date) SELECT 'M' || k || '-' || i, t(), 8, 1, 1, '2026-11-01' FROM generate_series(1, 500) i;
      IF (SELECT count(*) FROM movement_log) <> 500 THEN RAISE EXCEPTION 'not one movement for each batch'; END IF;
    EXCEPTION WHEN unique_violation THEN f := f + 1; END;
  END LOOP; RETURN f; END $$;
SQL
D1=$(opposite true); D2=$(opposite false)
[ "$D1" != 0 ] && [ "$D2" != 0 ] || die "1. no deadlock showed ($D1, $D2)"
echo "ok 1  before: 4,000 bills naming two products in either order: $D1 fail with a deadlock on a stocked shelf, $D2 on an empty one"
M=$($PSQL -c "SELECT many()"); [ "$M" != 0 ] || die "1. no movement id clash in 60 x 500"
echo "ok 1  before: 500 products counted in one transaction, 60 times: $M times two movements got one id and all 500 failed"
M=$($PSQL -c "SELECT many_batches()"); [ "$M" != 0 ] || die "1. no movement id clash in 60 x 500 batches"
echo "ok 1  before: the same for 500 batches and the trigger that logs them: $M of 60 failed"

# ---- 3a. one fixed list of 3,000 sales, dispatches, edits, returns, voids, moves and counts
cat > "$DIR/run.sql" <<'SQL'
SET client_min_messages = warning;
SELECT wipe();
SELECT setseed(0.262);
CREATE TEMP TABLE said (n int, what text, answer text);
INSERT INTO products (id, tenant_id, name, "costPrice", stock, product_type) SELECT 'P' || i, t(), 'P' || i, round((random() * 90 + 1)::numeric, 2), 0, CASE WHEN i > 58 THEN 'SERVICE' ELSE 'GOODS' END FROM generate_series(1, 60) i;
INSERT INTO product_batches (product_id, tenant_id, unit_cost, qty_received, qty_remaining, received_date, expiry_date, created_at, origin)
  SELECT 'P' || (1 + i % 45), t(), round((random() * 90)::numeric, 4), 60, round((random() * 60)::numeric, 3), date '2026-10-01' + (random() * 30)::int, CASE WHEN i % 3 = 0 THEN date '2027-01-01' + i END, timestamptz '2026-10-01' + i * interval '1 minute', 'PURCHASE' FROM generate_series(1, 200) i;
SELECT setseed(0.263);   -- the trigger's old id drew from random() for each batch
INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity) SELECT w(), 'P' || i, t(), round((random() * 800)::numeric, 2) FROM generate_series(1, 40) i;
-- the list is drawn first: the old movement id draws from random() too
CREATE TEMP TABLE todo AS SELECT n, 1 + floor(random() * 12)::int AS k, 'N' || (1 + floor(random() * n)) AS b, round((random() * 9)::numeric, 3) + 0.001 AS q,
  (SELECT jsonb_agg(li(CASE WHEN random() < 0.02 THEN 'typed' ELSE 'P' || (1 + floor(random() * 60)) END, round((random() * 9)::numeric, 3) + 0.001)) FROM generate_series(1, 1 + (n * 7 % 5)) i) AS items
  FROM generate_series(1, 3000) n;
DO $$ DECLARE items jsonb; n int; k int; b text; a text; q numeric; BEGIN
  FOR n, k, b, q, items IN SELECT * FROM todo ORDER BY todo.n LOOP
    a := NULL;
    BEGIN
      IF n < 100 OR k <= 6 THEN a := 'sale';  PERFORM sale('N' || n, items, CASE WHEN k = 1 THEN 'DELIVERY' ELSE 'PICKUP' END, CASE WHEN k = 2 THEN van() WHEN k = 3 THEN shelf(1) END);
      ELSIF k = 7 THEN a := 'dispatch';  PERFORM dispatch_sale(id, u()) FROM (SELECT id FROM sales WHERE fulfillment_status = 'PENDING_DISPATCH' AND voided_at IS NULL ORDER BY id LIMIT 1) x;
      ELSIF k = 8 THEN a := 'edit ' || b;  PERFORM edit(b, items);
      ELSIF k = 9 THEN a := 'return ' || b;  PERFORM ret('RT' || n, b, (SELECT COALESCE(jsonb_agg(li(e ->> 'id', round((e ->> 'quantity')::numeric / 2, 3))), '[]') FROM sales s, jsonb_array_elements(s.items) e WHERE s.id = b));
      ELSIF k = 10 THEN a := 'void ' || b;  PERFORM void_sale(b, 'x', u());  IF n % 2 = 0 THEN PERFORM unvoid_sale(b, NULL, u()); END IF;
      ELSIF k = 11 THEN a := 'move';  PERFORM transfer_inventory_atomic(items -> 0 ->> 'id', w(), shelf(n % 8), q, t(), 'x');
      ELSE a := 'count';  PERFORM adjust_inventory_atomic(items -> 0 ->> 'id', CASE WHEN n % 3 = 0 THEN shelf(n % 8) WHEN n % 3 = 1 THEN van() END, CASE WHEN n % 2 = 0 THEN q ELSE -q END, 'count', 'x', t(), p_consume_batches => n % 5 < 3);
      END IF;
      INSERT INTO said VALUES (n, a, 'ok');
    EXCEPTION WHEN raise_exception OR check_violation THEN INSERT INTO said VALUES (n, a, SQLERRM); END;
  END LOOP;
END $$;
SELECT 'said', n, what, answer FROM said ORDER BY n;
SELECT 'sale', id, fulfillment_status, sale_type, "totalCogs", "paidAmount", voided_at IS NULL FROM sales ORDER BY id;
SELECT 'product', id, stock, "costPrice" FROM products ORDER BY id;
SELECT 'balance', location_id, product_id, tenant_id, quantity, deleted_at FROM inventory_balances ORDER BY 2, 3;
SELECT 'move', product_id, type, quantity, reason, warehouse_id FROM movement_log ORDER BY 2, 5, 3, 4, 6;
SELECT 'batch', product_id, unit_cost, qty_received, qty_remaining, origin, note FROM product_batches ORDER BY 2, 3, 4, 5, 6, 7;
SELECT 'taken', sale_id, product_id, qty_taken, unit_cost FROM sale_batch_consumption ORDER BY 2, 3, 4, 5;
SELECT 'returned', return_id, line_no, quantity, cost_price FROM sales_return_items ORDER BY 2, 3;
SELECT 'van', product_id, movement_type, qty_delta, qty_after FROM vehicle_stock_movements ORDER BY 2, 3, 4, 5;
SQL
$PSQL -f "$DIR/run.sql" > "$DIR/before" 2> "$DIR/err" || die "3. $(cat "$DIR/err")"
[ -s "$DIR/err" ] && die "3. $(head -3 "$DIR/err")"
for what in sale dispatch edit return void move count; do
  [ "$(grep -cE "^said\|[0-9]+\|$what[^|]*\|ok" "$DIR/before")" -gt 60 ] || die "3. too few that went through: $what"
done

# ---- 2. the migration
M1="$MIG/20270261_first_sales_at_once.sql";  M="$MIG/20270262_first_stock_at_once.sql"
$PSQL -1 -f "$M" > "$DIR/err" 2>&1 && die "2. it ran without 20270261"
grep -q 'apply 20270261 first' "$DIR/err" || die "2. $(cat "$DIR/err")"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs0" || die "2. a refused run changed something"
$PSQL -1 -f "$M1" 2> "$DIR/notes"
$PSQL -c "$DEFS" > "$DIR/defs1"
$PSQL -1 -f "$M" 2> "$DIR/notes"
[ "$(grep -c 'part . done' "$DIR/notes")" = 7 ] || die "2. $(cat "$DIR/notes")"
$PSQL -c "$DEFS" > "$DIR/defs2"
$PSQL -1 -f "$M" 2>/dev/null;  $PSQL -1 -f "$M1" 2>/dev/null
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs2" || die "2. a second run changed something"
echo "ok 2  seven parts in six functions, the cost part's md5 and the grants the same; wants 20270261 first; run twice"

$PSQL -f "$DIR/run.sql" > "$DIR/after" 2> "$DIR/err" || die "3. $(cat "$DIR/err")"
cmp "$DIR/before" "$DIR/after" || die "3. $(diff "$DIR/before" "$DIR/after" | head)"
echo "ok 3  3,000 sales, dispatches, edits, returns, voids, moves and counts one after another: all $(wc -l < "$DIR/after" | tr -d ' ') rows and answers the same"

# ---- 4. the races again
for f in adjust_inventory_atomic edit_sale process_sales_return; do for i in 1 2 3; do
  F=$(race $f); [ "$F" = 0 ] || die "4. $f: $F still fail: $($PSQL -c 'SELECT DISTINCT code, what FROM failed')"
  case $f in edit_sale) WANT="0|8";; *) WANT="8|8";; esac      # on the shelf | movements, for each product
  [ "$($PSQL -c "SELECT DISTINCT b.quantity, (SELECT count(*) FROM movement_log m WHERE m.product_id = p.id AND m.reason !~ '^(Van )?Sale: ')
       FROM products p JOIN inventory_balances b ON b.product_id = p.id AND b.location_id = w() WHERE p.id LIKE 'R%' AND p.id <> 'R0'")" = "$WANT" ] || die "4. $f: the shelf or the movements are off"
done; echo "ok 4  after: $f, 3 x 4,000 calls: none fails, every unit counted once"; done
for shelf in true false; do for i in 1 2; do
  F=$(opposite $shelf); [ "$F" = 0 ] || die "4. $F deadlocks"
  [ "$($PSQL -c "SELECT count(*) FROM failed")" = 0 ] || die "4. $($PSQL -c 'SELECT DISTINCT what FROM failed')"
  [ "$($PSQL -c "SELECT count(*), sum(quantity), (SELECT sum(100 - qty_remaining) FROM product_batches), (SELECT sum(\"totalCogs\") FROM sales) FROM movement_log")" = "8000|8000|8000|64000" ] || die "4. movements, batches or cost are off"
  [ "$($PSQL -c "SELECT count(*) FROM products p WHERE stock <> (SELECT CASE WHEN $shelf THEN 200 - count(*) ELSE 0 END FROM movement_log m WHERE m.product_id = p.id)")" = 0 ] || die "4. stock is off"
done; done
echo "ok 4  after: 4 x 4,000 bills naming two products in either order: no deadlock; movements, batches and cost all there once, stock = start - movements"
[ "$($PSQL -c "SELECT wipe()" -c "SELECT many() + many_batches()" | tail -1)" = 0 ] || die "4. movement ids still clash"
echo "ok 4  after: 500 products, then 500 batches, in one transaction, 60 times each: no two movements with one id"

# ---- 5. an edited bill never saves without taking its stock
$PSQL -f "$DIR/run.sql" > /dev/null 2>&1
$PSQL -c "SELECT sale('G', '[{\"id\":\"P2\",\"quantity\":1,\"name\":\"two\"}]')" -c "UPDATE inventory_balances SET tenant_id = gen_random_uuid() WHERE product_id = 'P1' AND location_id = w()" > /dev/null
STATE="SELECT (SELECT count(*) FROM movement_log), (SELECT sum(quantity) FROM inventory_balances), (SELECT sum(qty_remaining) FROM product_batches), (SELECT items FROM sales WHERE id = 'G')"
$PSQL -c "$STATE" > "$DIR/s0"
$PSQL -c "SELECT edit('G', '[{\"id\":\"P1\",\"quantity\":1,\"name\":\"one\"}]')" > "$DIR/err" 2>&1 && die "5. the edit went through"
grep -q 'stock record of one at this place is filed under another shop' "$DIR/err" || die "5. $(cat "$DIR/err")"
$PSQL -c "$STATE" | cmp -s - "$DIR/s0" || die "5. a refused edit wrote something"
$PSQL -c "SELECT edit('G', '[{\"id\":\"P59\",\"quantity\":1,\"name\":\"a service\"}]')" > /dev/null
echo "ok 5  an edit onto a stock row filed under another shop is refused, nothing written; a service goes through"

# ---- 6. undone
$PSQL -1 -f "$HERE/first_stock_at_once_undo.sql" 2>/dev/null
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs1" || die "6. undo is not exact"
echo "ok 6  undone exactly, back to 20270261"
echo "ALL OK"
