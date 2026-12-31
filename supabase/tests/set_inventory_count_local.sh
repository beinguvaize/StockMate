#!/bin/sh
# set_inventory_count (20270260) on a throwaway local Postgres 17, never on
# Supabase. adjust_inventory_atomic, process_sale, transfer_inventory_atomic and
# the stock triggers are the recorded ones; the tables hold only the columns
# those touch.
#
#   1. the fault: "Set to" sent as a difference, with a sale in between and with
#      a product that has no balance row
#   2. the count is the result: one place, several, a van, no row, a drifted
#      figure, no warehouse; a second count of the same writes nothing; 3,000
#      random decimal counts
#   3. the rows it writes are the ones adjust_inventory_atomic writes for the
#      same difference: balance, movement, batches, costPrice
#   4. refusals write nothing and leave the id free; a resend changes nothing,
#      also after a sale
#   5. two connections: a sale before, a sale after, a first sale of a product
#      with no row, the same press twice, two counts, a van load
#   6. one version, grants, run twice, stops on a foreign function, undone
#
#   supabase/tests/set_inventory_count_local.sh
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54360).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PG_TEST_PORT:-54360}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG="$HERE/../migrations"
REF="$HERE/../reference/prod-functions"
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17 at $BIN" >&2; exit 2; }
DIR=$(mktemp -d "${TMPDIR:-/tmp}/setcount.XXXXXX")
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale=C >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w \
  -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off -c TimeZone=UTC" start >/dev/null
PSQL="$BIN/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d postgres"
die() { echo "FAIL $*" >&2; exit 1; }

$PSQL <<'SQL'
CREATE ROLE anon NOLOGIN;  CREATE ROLE authenticated NOLOGIN;  CREATE ROLE service_role NOLOGIN;
CREATE SCHEMA auth;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000aa'::uuid $$;
CREATE FUNCTION public.current_tenant_id() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULLIF(COALESCE(current_setting('t.shop', true), '00000000-0000-0000-0000-0000000000b1'), 'none')::uuid $$;
CREATE FUNCTION public.is_global_admin() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT false $$;
CREATE FUNCTION public.is_restoring() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT COALESCE(current_setting('app.restoring', true), '') = 'on' $$;
CREATE TABLE processed_ops (fn text, op_id text, tenant_id uuid, PRIMARY KEY (fn, op_id));
CREATE TABLE users (id text PRIMARY KEY, tenant_id uuid, roles text[]);
CREATE TABLE clients (id text PRIMARY KEY, tenant_id uuid);
CREATE TABLE business_profile (tenant_id uuid, block_negative_stock boolean, deleted_at timestamptz);
CREATE TABLE products (id text PRIMARY KEY, tenant_id uuid, name text, "costPrice" numeric, stock numeric DEFAULT 0, product_type text, deleted_at timestamptz);
CREATE TABLE inventory_locations (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid, name text, type text, reference_id text, created_at timestamptz DEFAULT now());
CREATE TABLE inventory_balances (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), location_id uuid, product_id text, tenant_id uuid,
  quantity double precision DEFAULT 0, updated_at timestamptz DEFAULT now(), deleted_at timestamptz,
  UNIQUE (product_id, location_id), UNIQUE (location_id, product_id, tenant_id));
CREATE TABLE movement_log (id text PRIMARY KEY, date text, product_id text, product_name text, type text, quantity numeric, reason text, user_id text, tenant_id uuid, warehouse_id text);
CREATE TABLE product_batches (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), product_id text, tenant_id uuid, purchase_id text, unit_cost numeric, qty_received numeric,
  qty_remaining numeric, received_date date, expiry_date date, note text, origin text, cost_basis text, created_at timestamptz DEFAULT clock_timestamp(), updated_at timestamptz, deleted_at timestamptz);
CREATE TABLE vehicle_stock_movements (tenant_id uuid, vehicle_id text, product_id text, movement_type text, qty_delta numeric, qty_after numeric,
  reference_id text, reference_type text, notes text, recorded_by text);
CREATE TABLE sales (id text PRIMARY KEY, tenant_id uuid, "shopId" text, items jsonb, "totalAmount" numeric, "paymentMethod" text, "paymentStatus" text, "paidAmount" numeric,
  status text, date text, "bookedBy" text, sale_type text, route_id text, delivery_method text, fulfillment_status text, source_app text, location_id uuid,
  discount numeric, sold_at timestamptz, "totalCogs" numeric, "vehicleId" text, "customerInfo" jsonb, bill_no text, gst_after_discount boolean DEFAULT false, created_at timestamptz DEFAULT now(), deleted_at timestamptz);
CREATE TABLE sale_items (sale_id text CONSTRAINT sale_items_sale_id_fkey REFERENCES sales(id) DEFERRABLE);
CREATE FUNCTION write_sale_lines(text, uuid, jsonb) RETURNS void LANGUAGE sql AS '';  -- the bill's lines: no stock in them
CREATE TABLE sale_batch_consumption (id uuid, tenant_id uuid, sale_id text, product_id text, batch_id uuid, qty_taken numeric, unit_cost numeric);
SQL
# load FILE: a recorded function
load() { { cat "$REF/$1.sql"; echo ';'; } > "$DIR/fn.sql"; $PSQL -f "$DIR/fn.sql"; }
for f in sync_product_stock_sum skip_stock_rows_for_services resolve_adjustment_cost recompute_product_cost adjust_inventory_atomic process_sale; do load $f; done
$PSQL -f "$MIG/20261014_transfer_stock_between_locations.sql"
$PSQL <<'SQL'
-- 20270141's one line, so the body is production's
DO $$ DECLARE d text := pg_get_functiondef('public.adjust_inventory_atomic'::regproc); BEGIN
  EXECUTE replace(d, 'IF p_tenant_id <> public.current_tenant_id() AND', 'IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND'); END $$;
CREATE TRIGGER trg_sync_product_stock AFTER INSERT OR DELETE OR UPDATE OF quantity ON inventory_balances FOR EACH ROW EXECUTE FUNCTION sync_product_stock_sum();
CREATE TRIGGER trg_skip_service_balance BEFORE INSERT ON inventory_balances FOR EACH ROW EXECUTE FUNCTION skip_stock_rows_for_services();
CREATE TRIGGER trg_skip_service_movement BEFORE INSERT ON movement_log FOR EACH ROW EXECUTE FUNCTION skip_stock_rows_for_services();

-- ── a made-up shop: an old warehouse, a newer one, a van ──
CREATE FUNCTION t() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000b1'::uuid $$;
CREATE FUNCTION loc(n text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT ('00000000-0000-0000-0000-0000000000' || CASE n WHEN 'W1' THEN 'c1' WHEN 'W2' THEN 'c2' WHEN 'VAN' THEN 'c3' ELSE 'c9' END)::uuid $$;
INSERT INTO users VALUES ('00000000-0000-0000-0000-0000000000aa', t(), '{OWNER}');
-- the newer warehouse is stored first: "any warehouse" would take it
INSERT INTO inventory_locations VALUES (loc('W2'), t(), 'New store', 'WAREHOUSE', NULL, '2026-06-01'), (loc('W1'), t(), 'Main', 'WAREHOUSE', NULL, '2026-01-01'),
  (loc('VAN'), t(), 'Van', 'VEHICLE', 'V1', '2026-02-01'), (loc('X'), '00000000-0000-0000-0000-0000000000b2', 'Not ours', 'WAREHOUSE', NULL, '2026-01-01');
-- a product: its costPrice is 10, and one batch at 8 holds what p_batch says
CREATE PROCEDURE prod(p_id text, p_stock numeric, w1 numeric, w2 numeric, van numeric, p_batch numeric) LANGUAGE plpgsql AS $$ BEGIN
  INSERT INTO products (id, tenant_id, name, "costPrice", stock) VALUES (p_id, t(), p_id, 10, p_stock);
  INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity)
    SELECT l, p_id, t(), q FROM (VALUES (loc('W1'), w1), (loc('W2'), w2), (loc('VAN'), van)) v(l, q) WHERE q IS NOT NULL;
  IF p_batch > 0 THEN INSERT INTO product_batches (product_id, tenant_id, purchase_id, unit_cost, qty_received, qty_remaining, received_date, origin, cost_basis)
    VALUES (p_id, t(), 'PUR', 8, p_batch, p_batch, '2026-11-01', 'PURCHASE', 'SUPPLIER_BILL'); END IF;
END $$;
CREATE FUNCTION sale(p_id text, p_prod text, p_qty numeric, p_loc text DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  SELECT process_sale(p_id, p_items => jsonb_build_array(jsonb_build_object('id', p_prod, 'quantity', p_qty, 'name', p_prod)), p_total_amount => 100,
    p_date => '2026-12-05', p_user_id => auth.uid(), p_location_id => CASE WHEN p_loc IS NOT NULL THEN loc(p_loc) END, p_tenant_id => t()) $$;
-- one product, everything stock writes, without the made-up ids
CREATE FUNCTION pic(p text) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(E'\n',
    (SELECT concat_ws(' ', 'stock', trim_scale(stock), 'cost', trim_scale("costPrice")) FROM products WHERE id = p),
    (SELECT string_agg(concat_ws(' ', 'bal', l.name, b.quantity), E'\n' ORDER BY l.name) FROM inventory_balances b JOIN inventory_locations l ON l.id = b.location_id WHERE product_id = p),
    (SELECT string_agg(concat_ws(' ', 'mov', type, trim_scale(quantity), reason, user_id), E'\n' ORDER BY type, quantity, reason) FROM movement_log WHERE product_id = p),
    (SELECT string_agg(concat_ws(' ', 'bat', trim_scale(unit_cost), trim_scale(qty_received), trim_scale(qty_remaining), note, origin, cost_basis), E'\n' ORDER BY created_at) FROM product_batches WHERE product_id = p),
    (SELECT string_agg(concat_ws(' ', 'van', movement_type, trim_scale(qty_delta), trim_scale(qty_after), reference_type, notes), E'\n' ORDER BY notes) FROM vehicle_stock_movements WHERE product_id = p)) $$;
CREATE FUNCTION want(what text, got text, expected text) RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  IF got IS DISTINCT FROM expected THEN RAISE EXCEPTION E'FAIL %\ngot:\n%\nexpected:\n%', what, got, expected; END IF; END $$;

-- ── 1. the fault ──
CALL prod('F1', 50, 50, NULL, NULL, 50);
CALL prod('F2', 50, NULL, NULL, NULL, 0);
SELECT sale('SF1', 'F1', 5);
SELECT adjust_inventory_atomic('F1', NULL, 70 - 50, 'Count', NULL, t(), p_consume_batches => true);
SELECT adjust_inventory_atomic('F2', NULL, 70 - 50, 'Count', NULL, t(), p_consume_batches => true);
SELECT want('1. fault', (SELECT string_agg(id || ' ' || trim_scale(stock), ', ' ORDER BY id) FROM products), 'F1 65, F2 20');
SQL
echo "ok 1  before: 50 shown, set to 70: a sale of 5 in between leaves 65; a product with no balance row ends at 20"

M="$MIG/20270260_set_inventory_count.sql"
$PSQL -1 -f "$M"
BODY="SELECT md5(prosrc) FROM pg_proc WHERE proname = 'set_inventory_count'"

$PSQL <<'SQL'
CREATE FUNCTION cnt(p text, n numeric, op text, l text DEFAULT NULL, cost numeric DEFAULT NULL) RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(' ', r->>'duplicate', trim_scale((r->>'before')::numeric), trim_scale((r->>'difference')::numeric), trim_scale((r->>'stock')::numeric))
    FROM set_inventory_count(t(), p, n, 'Count', op, CASE WHEN l IS NOT NULL THEN loc(l) END, cost) r $$;

-- volatile: they see what the count beside them in a statement has just written
CREATE FUNCTION places(p text) RETURNS text LANGUAGE sql AS $$ SELECT string_agg(quantity::text, ' ' ORDER BY location_id) FROM inventory_balances WHERE product_id = p $$;
CREATE FUNCTION moves(p text) RETURNS bigint LANGUAGE sql AS $$ SELECT count(*) FROM movement_log WHERE product_id = p $$;

-- ── 2. the count is the result ──
CALL prod('A', 50, 50, NULL, NULL, 50);
SELECT want('2. up', cnt('A', 70, 'a1'), 'false 50 20 70');
SELECT want('2. up rows', pic('A'), E'stock 70 cost 8\nbal Main 70\nmov IN 20 Count 00000000-0000-0000-0000-0000000000aa\nbat 8 50 50 PURCHASE SUPPLIER_BILL\nbat 8 20 20 Count ADJUSTMENT LAST_KNOWN');
SELECT want('2. again', cnt('A', 70, 'a2') || ' ' || moves('A'), 'false 70 0 70 1');
SELECT want('2. down', cnt('A', 12.5, 'a3'), 'false 70 -57.5 12.5');
SELECT want('2. down batches', (SELECT string_agg(trim_scale(qty_remaining)::text, ' ' ORDER BY created_at) FROM product_batches WHERE product_id = 'A'), '0 12.5');
SELECT want('2. to nothing', cnt('A', 0, 'a4'), 'false 12.5 -12.5 0');
-- no balance row: the shop's 50 is opened in the oldest warehouse, only the difference is a movement
CALL prod('B', 50, NULL, NULL, NULL, 0);
SELECT want('2. no row', cnt('B', 70, 'b1'), 'false 50 20 70');
SELECT want('2. no row rows', pic('B'), E'stock 70 cost 10\nbal Main 70\nmov IN 20 Count 00000000-0000-0000-0000-0000000000aa\nbat 10 20 20 Count ADJUSTMENT ESTIMATED');
CALL prod('B2', 50, NULL, NULL, NULL, 0);
SELECT want('2. no row, same count', cnt('B2', 50, 'b2') || E'\n' || pic('B2'), E'false 50 0 50\nstock 50 cost 10\nbal Main 50');
-- a van first would add its 8 to the shop's 50 (refused, part 4); the main store first, then the van
CALL prod('B3', 50, NULL, NULL, NULL, 0);
SELECT want('2. no row, main store then a van', cnt('B3', 42, 'b3', 'W1') || ', ' || cnt('B3', 8, 'b3', 'VAN') || ' ' || places('B3'), 'false 50 -8 42, false 0 8 50 42 8');
CALL prod('B5', 0, NULL, NULL, NULL, 0);
SELECT want('2. no row, nothing shown, a van counted', cnt('B5', 8, 'b5', 'VAN') || ' ' || places('B5'), 'false 0 8 8 0 8');
CALL prod('B4', -3, NULL, NULL, NULL, 0);
SELECT want('2. below nothing', cnt('B4', 4, 'b4'), 'false 0 4 4');
-- several places: the shop's total, or one place
CALL prod('C', 60, 30, 20, 10, 60);
SELECT want('2. total', cnt('C', 45, 'c1') || ' ' || places('C'), 'false 60 -15 45 15 20 10');
SELECT want('2. the van', cnt('C', 4, 'c2', 'VAN') || ' ' || places('C'), 'false 10 -6 39 15 20 4');
SELECT want('2. the van movement', (SELECT concat_ws(' ', movement_type, trim_scale(qty_delta), trim_scale(qty_after), vehicle_id) FROM vehicle_stock_movements WHERE product_id = 'C'), 'ADJUSTMENT -6 4 V1');
SELECT want('2. the least the total can be', cnt('C', 24, 'c3'), 'false 39 -15 24');
-- only a van holds it: the warehouse's row is made
CALL prod('D', 10, NULL, NULL, 10, 0);
SELECT want('2. van only', cnt('D', 25, 'd1') || ' ' || places('D'), 'false 10 15 25 15 10');
-- products.stock had drifted from its rows: the rows are the figure
CALL prod('E', 0, 40, NULL, NULL, 0);  UPDATE products SET stock = 3 WHERE id = 'E';
SELECT want('2. drifted, same count', cnt('E', 40, 'e1') || ' ' || moves('E'), 'false 40 0 40 0');
UPDATE products SET stock = 3 WHERE id = 'E';
SELECT want('2. drifted', cnt('E', 41, 'e2'), 'false 40 1 41');
-- 0.1 + 0.2: no long tail in the difference
CALL prod('G', 0, 0.1, NULL, 0.2, 0);
SELECT want('2. decimals', cnt('G', 0.3, 'g1'), 'false 0.3 0 0.3');
SELECT want('2. finer than 6 places', cnt('G', 1.23456789, 'g2'), 'false 0.3 0.934568 1.234568');
-- 444 on the screen, counted 45.5: ended at 45.4999999999998 before the row was set to the count, and a second count moved the hair
CALL prod('G3', 444, 443.9999999999998, NULL, NULL, 444);
SELECT want('2. 444 to 45.5', cnt('G3', 45.5, 'g4') || ' ' || places('G3') || ' ' || cnt('G3', 45.5, 'g5') || ' ' || moves('G3'), 'false 444 -398.5 45.5 45.5 false 45.5 0 45.5 1');
-- a row a hair off, as sales of decimals leave one: put right, and nothing moved
CALL prod('G2', 45.5, 45.4999999999998, NULL, NULL, 45.5);
SELECT want('2. a hair off', cnt('G2', 45.5, 'g3') || ' ' || places('G2') || ' ' || moves('G2') || ' ' || (SELECT count(*) FROM product_batches WHERE product_id = 'G2'), 'false 45.5 0 45.5 45.5 0 1');
-- a row below nothing (a first row is written raw by adjust_inventory_atomic)
CALL prod('H', 0, -5, NULL, NULL, 0);
SELECT want('2. below nothing', cnt('H', 10, 'h1'), 'false -5 15 10');
-- a shop with no warehouse gets the one its first sale would make
DO $$ DECLARE s uuid := '00000000-0000-0000-0000-0000000000b3'; r jsonb; BEGIN
  PERFORM set_config('t.shop', s::text, true);
  INSERT INTO products (id, tenant_id, name, stock) VALUES ('N', s, 'N', 6);
  r := set_inventory_count(s, 'N', 9, '  ', 'n1');
  PERFORM want('2. no warehouse', (r->>'stock') || ' ' || (SELECT name || ' ' || type FROM inventory_locations WHERE tenant_id = s) || ' ' || (SELECT reason FROM movement_log WHERE product_id = 'N'), '9 Main Warehouse WAREHOUSE Stock count');
END $$;
SQL
echo "ok 2  the count is the result: up, down, to 0, no row, below 0, three places, a van, drifted, decimals, no warehouse; the same count again writes no movement"

$PSQL <<'SQL'
-- 3,000 products with decimals, sold from, then counted: the shop's total, the warehouse or the van
DO $$ DECLARE i int; p text; n numeric; at text; a numeric; bad text; before text; dust int := 0; BEGIN
  PERFORM setseed(0.619);
  FOR i IN 1..3000 LOOP
    p := 'U' || i;
    a := round((random() * 900)::numeric, 1 + i % 3);
    CALL prod(p, 0, a, CASE WHEN i % 3 = 0 THEN round((random() * 50)::numeric, 3) END, CASE WHEN i % 2 = 0 THEN round((random() * 50)::numeric, 2) END, a);
    FOR k IN 1..12 LOOP
      UPDATE inventory_balances SET quantity = GREATEST(0, quantity - round((random() * a / 6)::numeric, 3)) WHERE product_id = p;
    END LOOP;
    IF EXISTS (SELECT 1 FROM inventory_balances WHERE product_id = p AND quantity::numeric <> round(quantity::numeric, 6)) THEN dust := dust + 1; END IF;
    at := (ARRAY[NULL, 'W1', 'VAN'])[1 + i % 3];
    n := round((100 + random() * 900)::numeric, i % 4);
    PERFORM cnt(p, n, p, at);
    SELECT concat_ws(' ', p, at, n, x.stock, x.here, x.total) INTO bad FROM (
      SELECT stock, (SELECT sum(quantity)::numeric FROM inventory_balances b WHERE b.product_id = p) AS total,
             (SELECT quantity::numeric FROM inventory_balances b WHERE b.product_id = p AND location_id = loc(COALESCE(at, 'W1'))) AS here FROM products WHERE id = p) x
      WHERE x.stock <> x.total OR n <> CASE WHEN at IS NULL THEN x.stock ELSE x.here END;
    IF bad IS NOT NULL THEN RAISE EXCEPTION 'FAIL 2. not the count: %', bad; END IF;
    before := pic(p) || (SELECT string_agg(ctid::text, ' ' ORDER BY id) FROM inventory_balances WHERE product_id = p);
    PERFORM cnt(p, n, p || ' again', at);
    IF pic(p) || (SELECT string_agg(ctid::text, ' ' ORDER BY id) FROM inventory_balances WHERE product_id = p) <> before THEN
      RAISE EXCEPTION E'FAIL 2. a second count wrote something: %\n%\n%', p, before, pic(p); END IF;
    DELETE FROM movement_log WHERE product_id = p;  -- its ids are a second and 5 hex digits: 3,000 in one transaction would clash
  END LOOP;
  IF dust < 300 THEN RAISE EXCEPTION 'FAIL 2. only % of the rows were a hair off: this proves little', dust; END IF;
END $$;
DELETE FROM products WHERE id LIKE 'U%';
SQL
echo "ok 2b 3,000 decimal counts of products a hair off or not: exactly the count, the total is the sum of the rows, and counting again writes nothing"

$PSQL <<'SQL'
-- the same product twice; one counted, one moved by the same difference as the stock screen does today
DO $$ DECLARE d record; n int := 0; BEGIN
  FOR d IN SELECT * FROM (VALUES (65, NULL::numeric), (65, 12.345678), (20, NULL), (20, 12), (0, NULL)) v(c, cost) LOOP
    CALL prod('Z' || n || 'a', 50, 50, NULL, NULL, 30);  CALL prod('Z' || n || 'b', 50, 50, NULL, NULL, 30);
    PERFORM cnt('Z' || n || 'a', d.c, 'z' || n, NULL, d.cost);
    PERFORM adjust_inventory_atomic('Z' || n || 'b', loc('W1'), d.c - 50, 'Count', auth.uid()::text, t(), p_consume_batches => true, p_unit_cost => CASE WHEN d.c > 50 THEN d.cost END);
    PERFORM want('3. ' || n, pic('Z' || n || 'a'), pic('Z' || n || 'b'));
    n := n + 1;
  END LOOP;
END $$;
SQL
echo "ok 3  same rows as adjust_inventory_atomic for the same difference: balance, movement, batches, costPrice (5 cases, with and without a price)"

$PSQL <<'SQL'
CREATE FUNCTION allrows() RETURNS text LANGUAGE sql AS $$
  SELECT md5((SELECT string_agg(pic(id), E'\n' ORDER BY id) FROM products) || (SELECT count(*) || ' ' FROM processed_ops) || (SELECT count(*) FROM inventory_locations)) $$;
CALL prod('R', 60, 20, 10, 30, 60);  CALL prod('Rgone', 5, 5, NULL, NULL, 0);  UPDATE products SET deleted_at = now() WHERE id = 'Rgone';
CALL prod('Rnew', 50, NULL, NULL, NULL, 0);  CALL prod('Rserv', 0, NULL, NULL, NULL, 0);  UPDATE products SET product_type = 'SERVICE' WHERE id = 'Rserv';
INSERT INTO products (id, tenant_id, name) VALUES ('Rother', '00000000-0000-0000-0000-0000000000b2', 'x');
DO $$ DECLARE c record; h text; before text := allrows(); BEGIN
  FOR c IN SELECT * FROM (VALUES ('R', 39::numeric, 'k', NULL, 'COUNT_BELOW_OTHER_PLACES'), ('R', NULL, 'k', NULL, 'COUNT_INVALID'), ('R', -1, 'k', NULL, 'COUNT_INVALID'),
      ('R', 'NaN', 'k', NULL, 'COUNT_INVALID'), ('R', 'Infinity', 'k', NULL, 'COUNT_INVALID'), ('R', 5, NULL, NULL, 'OP_ID_MISSING'), ('R', 5, ' ', NULL, 'OP_ID_MISSING'),
      ('nope', 5, 'k', NULL, 'PRODUCT_NOT_FOUND'), (NULL, 5, 'k', NULL, 'PRODUCT_NOT_FOUND'), ('Rgone', 5, 'k', NULL, 'PRODUCT_NOT_FOUND'), ('Rother', 5, 'k', NULL, 'PRODUCT_NOT_FOUND'),
      ('Rserv', 5, 'k', NULL, 'SERVICE_HAS_NO_STOCK'), ('Rnew', 5, 'k', 'VAN', 'COUNT_MAIN_STORE_FIRST'), ('Rnew', 5, 'k', 'W2', 'COUNT_MAIN_STORE_FIRST'), ('R', 5, 'k', 'X', 'LOCATION_NOT_FOUND')) v(p, n, op, l, code) LOOP
    BEGIN
      PERFORM cnt(c.p, c.n, c.op, c.l);
      RAISE EXCEPTION 'FAIL 4. % % accepted', c.p, c.code;
    EXCEPTION WHEN invalid_parameter_value THEN
      GET STACKED DIAGNOSTICS h = PG_EXCEPTION_HINT;
      PERFORM want('4. ' || SQLERRM, h, c.code);
    END;
  END LOOP;
  BEGIN PERFORM cnt('R', 39, 'k'); EXCEPTION WHEN OTHERS THEN
    PERFORM want('4. words', SQLERRM, 'Other places (a van or another warehouse) hold 40 of R, so the shop''s total cannot be set to 39. Count each place on its own. Nothing was changed.'); END;
  -- another shop's caller, and one with no shop
  FOREACH h IN ARRAY ARRAY['00000000-0000-0000-0000-0000000000b2', 'none'] LOOP
    BEGIN
      PERFORM set_config('t.shop', h, true);
      PERFORM cnt('R', 45, 'k');
      RAISE EXCEPTION 'FAIL 4. caller % accepted', h;
    EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  END LOOP;
  PERFORM set_config('t.shop', t()::text, true);
  PERFORM want('4. nothing written', allrows(), before);
  PERFORM want('4. the id is free', cnt('R', 45, 'k'), 'false 60 -15 45');
  PERFORM sale('SR', 'R', 2);
  before := allrows();
  PERFORM want('4. resend after a sale', cnt('R', 45, 'k'), 'true 43');
  PERFORM want('4. resend writes nothing', allrows(), before);
  -- one id for the whole stocktake: another product, or another place, is its own count
  PERFORM want('4. the id, another product', cnt('Rnew', 45, 'k'), 'false 50 -5 45');
  PERFORM want('4. the id, another place', cnt('R', 7, 'k', 'VAN'), 'false 30 -23 20');
END $$;
SQL
echo "ok 4  15 refusals, another shop's caller and one with no shop: nothing written, id free; a resend after a sale is a duplicate and leaves the sale; one id serves many products and places"

# race NAME FIRST SECOND: FIRST holds its rows for 1.5 s; SECOND must wait for it
race() {
  $PSQL -c "BEGIN; $2; SELECT pg_sleep(1.5); COMMIT;" > "$DIR/a" 2>&1 & A=$!
  sleep 0.5
  $PSQL -c "$3" > "$DIR/b" 2>&1 & B=$!
  sleep 0.5
  [ "$($PSQL -c "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock'")" = 1 ] || die "5. $1: the second did not wait: $(cat "$DIR/b")"
  wait "$A" || die "5. $1: $(cat "$DIR/a")"
  wait "$B" || die "5. $1: $(cat "$DIR/b")"
}
is() { GOT=$($PSQL -c "SELECT trim_scale(p.stock) || ' = ' || (SELECT sum(quantity) FROM inventory_balances b WHERE b.product_id = p.id) || ', moves ' || (SELECT count(*) FROM movement_log m WHERE m.product_id = p.id) FROM products p WHERE id = '$1'")
  [ "$GOT" = "$2" ] || die "5. $1: got $GOT, expected $2"; }
for p in Q1 Q2 Q5 Q6; do $PSQL -c "CALL prod('$p', 50, 50, NULL, NULL, 50)"; done
$PSQL -c "CALL prod('Q3', 50, NULL, NULL, NULL, 0)" -c "CALL prod('Q4', 50, NULL, NULL, NULL, 0)" -c "CALL prod('Q7', 60, 50, NULL, 10, 60)" -c "CALL prod('Q8', 60, 50, NULL, 10, 60)"
race "sale then count" "SELECT sale('S1', 'Q1', 5)" "SELECT cnt('Q1', 70, 'q1')";                     is Q1 "70 = 70, moves 2"
grep -qx 'false 45 25 70' "$DIR/b" || die "5. the count did not see the sale: $(cat "$DIR/b")"
race "count then sale" "SELECT cnt('Q2', 70, 'q2')" "SELECT sale('S2', 'Q2', 5)";                     is Q2 "65 = 65, moves 2"
race "first sale, no row, then count" "SELECT sale('S3', 'Q3', 5)" "SELECT cnt('Q3', 70, 'q3')";      is Q3 "70 = 70, moves 2"
race "count, no row, then first sale" "SELECT cnt('Q4', 70, 'q4')" "SELECT sale('S4', 'Q4', 5)";      is Q4 "65 = 65, moves 2"
race "the same press twice" "SELECT cnt('Q5', 70, 'q5')" "SELECT cnt('Q5', 70, 'q5')";                is Q5 "70 = 70, moves 1"
grep -qx 'true 70' "$DIR/b" || die "5. same press: $(cat "$DIR/b")"
race "two counts" "SELECT cnt('Q6', 70, 'q6a')" "SELECT cnt('Q6', 40, 'q6b')";                        is Q6 "40 = 40, moves 2"
race "van sale then a count of the total" "SELECT sale('S7', 'Q7', 4, 'VAN')" "SELECT cnt('Q7', 70, 'q7')"; is Q7 "70 = 70, moves 2"
race "van load then a count of the total" "SELECT transfer_inventory_atomic('Q8', loc('W1'), loc('VAN'), 20, t())" "SELECT cnt('Q8', 45, 'q8')"; is Q8 "45 = 45, moves 3"
echo "ok 5  two connections, 8 races: the later one waits; a sale before the count is in it, a sale after it comes off it"

[ "$($PSQL -c "SELECT provolatile, prosecdef, proconfig, proacl FROM pg_proc WHERE proname = 'set_inventory_count'")" = 'v|t|{search_path=public}|{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}' ] || die "6. settings or grants"
B1=$($PSQL -c "$BODY"); $PSQL -1 -f "$M" 2>/dev/null; [ "$($PSQL -c "$BODY")" = "$B1" ] || die "6. second run"
$PSQL -1 -f "$HERE/set_inventory_count_undo.sql"
[ -z "$($PSQL -c "$BODY")" ] || die "6. undo"
$PSQL -c "CREATE FUNCTION set_inventory_count(a int) RETURNS int LANGUAGE sql AS 'SELECT 1'"
$PSQL -1 -f "$M" > "$DIR/taken" 2>&1 && die "6. it ran over another function of the name"
grep -q 'already exists and is not this one' "$DIR/taken" || die "6. $(cat "$DIR/taken")"
echo "ok 6  one version, signed-in callers only, run twice, undone, stops when the name is taken"
echo "ALL OK"
