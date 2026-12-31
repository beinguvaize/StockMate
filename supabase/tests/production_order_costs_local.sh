#!/bin/sh
# complete_production_order (20270306) on a throwaway local Postgres 17, never on
# Supabase. The function is built from the migrations that made it and checked
# against the live md5; adjust_inventory_atomic, recompute_product_cost,
# process_sale and the triggers are the recorded ones; the tables hold only the
# columns those touch.
#
#   1. the faults, with worked numbers: batches left open, material cost at the
#      cost price, old cost price of the finished item, stock counted in one place
#      and taken from another
#   2. the same order after 20270306, then a sale of the finished item and of a
#      material (process_sale unchanged)
#   3. no batch at all, zero cost, decimals, second units, one material on two
#      lines, an item made from itself, no materials, no warehouse, deleted rows
#   3b. one material on two lines: Edit quantity (set_production_order_qty) and the
#      shortage check
#   3c. stock at the shared place, some of it there, no warehouse, no shared place,
#      the oldest warehouse deleted
#   4. refusals write nothing; a second completion changes nothing
#   5. 600 made-up orders: cost = what left the batches + the rest at cost price
#   6. two connections: the same order twice, two orders of one material, a sale
#      before and after, a quantity change, a sale of a new item as its build completes,
#      purchases of a new material as a build uses it
#   7. grants, other functions untouched, run twice, a foreign body stops it, undone
#
#   supabase/tests/production_order_costs_local.sh
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54367).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PG_TEST_PORT:-54367}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG="$HERE/../migrations"
REF="$HERE/../reference/prod-functions"
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17 at $BIN" >&2; exit 2; }
DIR=$(mktemp -d "${TMPDIR:-/tmp}/prodcost.XXXXXX")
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
CREATE TABLE products (id text PRIMARY KEY, tenant_id uuid, name text, "costPrice" numeric, stock numeric DEFAULT 0, product_type text, conversion_factor numeric, deleted_at timestamptz);
CREATE TABLE inventory_locations (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid, name text, type text, reference_id text, created_at timestamptz DEFAULT now(), deleted_at timestamptz);
CREATE TABLE inventory_balances (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), location_id uuid, product_id text, tenant_id uuid,
  quantity double precision DEFAULT 0, updated_at timestamptz DEFAULT now(), deleted_at timestamptz,
  UNIQUE (product_id, location_id), UNIQUE (location_id, product_id, tenant_id));
CREATE TABLE movement_log (id text PRIMARY KEY, date text, product_id text, product_name text, type text, quantity numeric, reason text, user_id text, tenant_id uuid, warehouse_id text);
CREATE TABLE product_batches (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), product_id text, tenant_id uuid, purchase_id text, unit_cost numeric NOT NULL CHECK (unit_cost >= 0), qty_received numeric NOT NULL CHECK (qty_received > 0),
  qty_remaining numeric NOT NULL CHECK (qty_remaining >= 0), received_date date, manufacturing_date date, expiry_date date, note text, origin text, cost_basis text, created_at timestamptz DEFAULT clock_timestamp(), updated_at timestamptz, deleted_at timestamptz);
CREATE TABLE vehicle_stock_movements (tenant_id uuid, vehicle_id text, product_id text, movement_type text, qty_delta numeric, qty_after numeric,
  reference_id text, reference_type text, notes text, recorded_by text);
CREATE TABLE sales (id text PRIMARY KEY, tenant_id uuid, "shopId" text, items jsonb, "totalAmount" numeric, "paymentMethod" text, "paymentStatus" text, "paidAmount" numeric,
  status text, date text, "bookedBy" text, sale_type text, route_id text, delivery_method text, fulfillment_status text, source_app text, location_id uuid,
  discount numeric, sold_at timestamptz, "totalCogs" numeric, "vehicleId" text, "customerInfo" jsonb, bill_no text, gst_after_discount boolean DEFAULT false, created_at timestamptz DEFAULT now(), deleted_at timestamptz);
CREATE TABLE sale_items (sale_id text CONSTRAINT sale_items_sale_id_fkey REFERENCES sales(id) DEFERRABLE);
CREATE TABLE bom (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid, finished_product_id text, output_qty numeric, deleted_at timestamptz);
CREATE TABLE bom_components (bom_id uuid, tenant_id uuid, raw_product_id text, quantity numeric, unit text, deleted_at timestamptz);
CREATE TABLE production_orders (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid NOT NULL, bom_id uuid, finished_product_id text NOT NULL, qty_produced numeric NOT NULL DEFAULT 0,
  status text NOT NULL DEFAULT 'DRAFT', material_cost numeric NOT NULL DEFAULT 0, other_cost numeric NOT NULL DEFAULT 0, total_cost numeric NOT NULL DEFAULT 0, unit_cost numeric NOT NULL DEFAULT 0, deleted_at timestamptz);
CREATE TABLE production_order_materials (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid NOT NULL, production_order_id uuid NOT NULL, raw_product_id text NOT NULL,
  qty_consumed numeric NOT NULL DEFAULT 0, unit_cost_at_build numeric NOT NULL DEFAULT 0, line_cost numeric NOT NULL DEFAULT 0, created_at timestamptz DEFAULT now(), deleted_at timestamptz);
CREATE TABLE production_costs (tenant_id uuid NOT NULL, production_order_id uuid NOT NULL, amount numeric NOT NULL DEFAULT 0, deleted_at timestamptz);
CREATE FUNCTION write_sale_lines(text, uuid, jsonb) RETURNS void LANGUAGE sql AS '';  -- the bill's lines: no stock in them
CREATE TABLE sale_batch_consumption (id uuid, tenant_id uuid, sale_id text, product_id text, batch_id uuid, qty_taken numeric, unit_cost numeric);
SQL
# load FILE: a recorded function
load() { { cat "$REF/$1.sql"; echo ';'; } > "$DIR/fn.sql"; $PSQL -f "$DIR/fn.sql"; }
for f in sync_product_stock_sum skip_stock_rows_for_services resolve_adjustment_cost recompute_product_cost adjust_inventory_atomic process_sale \
  tg_product_batches_classify tg_product_batches_log_movement; do load $f; done
$PSQL -f "$MIG/20261128_set_production_order_qty.sql"
# the function as it is live: 20260722's body, 20270141's one line, 20270205's search_path
{ awk '/^CREATE OR REPLACE FUNCTION public.complete_production_order/ { on = 1 } on { print } on && /^\$function\$;/ { exit }' "$MIG/20260722_guard_client_facing_definer_rpcs.sql"
  cat <<'SQL'
DO $$ DECLARE d text; f text; BEGIN FOREACH f IN ARRAY '{complete_production_order,set_production_order_qty}'::text[] LOOP d := pg_get_functiondef(f::regproc);
  EXECUTE replace(d, 'IF p_tenant_id <> public.current_tenant_id() AND', 'IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND'); END LOOP; END $$;
ALTER FUNCTION complete_production_order SET search_path = public;
REVOKE ALL ON FUNCTION complete_production_order FROM PUBLIC, anon;  GRANT EXECUTE ON FUNCTION complete_production_order TO authenticated, service_role;
SQL
} | $PSQL
BODY="SELECT string_agg(md5(prosrc), ' ' ORDER BY proname) FROM pg_proc WHERE proname IN ('complete_production_order', 'set_production_order_qty')"
LIVE='6f57bd910b4cdae15e6869403aaddf43 5cca97d5863f79edd3519f3a747a7eb8'
[ "$($PSQL -c "$BODY")" = "$LIVE" ] || die "not the live body: $($PSQL -c "$BODY")"
OTHERS="SELECT md5(string_agg(proname || prosrc, '' ORDER BY proname)) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname NOT IN ('complete_production_order', 'set_production_order_qty')"
$PSQL <<'SQL'
-- 20270141's one line, so the body is production's
DO $$ DECLARE d text := pg_get_functiondef('public.adjust_inventory_atomic'::regproc); BEGIN
  EXECUTE replace(d, 'IF p_tenant_id <> public.current_tenant_id() AND', 'IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND'); END $$;
CREATE TRIGGER trg_sync_product_stock AFTER INSERT OR DELETE OR UPDATE OF quantity ON inventory_balances FOR EACH ROW EXECUTE FUNCTION sync_product_stock_sum();
CREATE TRIGGER trg_skip_service_balance BEFORE INSERT ON inventory_balances FOR EACH ROW EXECUTE FUNCTION skip_stock_rows_for_services();
CREATE TRIGGER trg_skip_service_movement BEFORE INSERT ON movement_log FOR EACH ROW EXECUTE FUNCTION skip_stock_rows_for_services();
CREATE TRIGGER trg_product_batches_classify BEFORE INSERT ON product_batches FOR EACH ROW EXECUTE FUNCTION tg_product_batches_classify();
CREATE TRIGGER trg_product_batches_log_movement AFTER INSERT ON product_batches FOR EACH ROW EXECUTE FUNCTION tg_product_batches_log_movement();

-- ── a made-up shop: an old warehouse, a newer one, a van ──
CREATE FUNCTION t() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000b1'::uuid $$;
CREATE FUNCTION loc(n text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT ('00000000-0000-0000-0000-0000000000' || CASE n WHEN 'W1' THEN 'c1' WHEN 'W2' THEN 'c2' ELSE 'c3' END)::uuid $$;
INSERT INTO users VALUES ('00000000-0000-0000-0000-0000000000aa', t(), '{OWNER}');
INSERT INTO inventory_locations VALUES (loc('W1'), t(), 'Main', 'WAREHOUSE', NULL, '2026-01-01'),
  (loc('VAN'), t(), 'Van', 'VEHICLE', 'V1', '2026-02-01');
-- item(id, stock in Main, cost price, batches as {quantity, cost}, used in the order given)
CREATE PROCEDURE item(p_id text, p_stock numeric, p_cost numeric, p_batches numeric[] DEFAULT '{}') LANGUAGE plpgsql AS $$ BEGIN
  INSERT INTO products (id, tenant_id, name, "costPrice") VALUES (p_id, t(), p_id, p_cost);
  IF p_stock IS NOT NULL THEN INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity) VALUES (loc('W1'), p_id, t(), p_stock); END IF;
  FOR i IN 1..COALESCE(array_length(p_batches, 1), 0) LOOP
    INSERT INTO product_batches (product_id, tenant_id, purchase_id, unit_cost, qty_received, qty_remaining, received_date, origin)
      VALUES (p_id, t(), 'PUR', p_batches[i][2], p_batches[i][1], p_batches[i][1], date '2026-11-01' + i, 'PURCHASE');
  END LOOP; END $$;
CREATE FUNCTION order_id(n text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT md5(n)::uuid $$;
CREATE PROCEDURE build(n text, p_make text, p_qty numeric, p_mats jsonb, p_other numeric DEFAULT 0) LANGUAGE plpgsql AS $$ BEGIN
  INSERT INTO production_orders (id, tenant_id, finished_product_id, qty_produced) VALUES (order_id(n), t(), p_make, p_qty);
  INSERT INTO production_order_materials (tenant_id, production_order_id, raw_product_id, qty_consumed, created_at)
    SELECT t(), order_id(n), m ->> 0, (m ->> 1)::numeric, timestamptz '2026-12-01' + o * interval '1 s' FROM jsonb_array_elements(p_mats) WITH ORDINALITY x(m, o);
  IF p_other <> 0 THEN INSERT INTO production_costs VALUES (t(), order_id(n), p_other); END IF; END $$;
CREATE FUNCTION num(n numeric) RETURNS text LANGUAGE sql AS $$ SELECT trim_scale(ROUND(n, 6))::text $$;
CREATE FUNCTION done(n text) RETURNS text LANGUAGE sql AS $$
  SELECT COALESCE(r ->> 'error', concat_ws(' ', num((r ->> 'material_cost')::numeric), num((r ->> 'other_cost')::numeric), num((r ->> 'total_cost')::numeric), num((r ->> 'unit_cost')::numeric)))
    FROM complete_production_order(order_id(n), t()) r $$;
-- "stock @ cost price | open batches"
CREATE FUNCTION pic(p text) RETURNS text LANGUAGE sql AS $$
  SELECT num(stock) || ' @ ' || num("costPrice") || ' | ' || COALESCE((SELECT string_agg(num(qty_remaining) || ' x ' || num(unit_cost), ', ' ORDER BY received_date, created_at) FROM product_batches b
    WHERE product_id = p AND qty_remaining > 0 AND deleted_at IS NULL), 'none') FROM products WHERE id = p $$;
CREATE FUNCTION sale(p_id text, p_prod text, p_qty numeric) RETURNS text LANGUAGE sql AS $$
  SELECT process_sale(p_id, p_items => jsonb_build_array(jsonb_build_object('id', p_prod, 'quantity', p_qty, 'name', p_prod)), p_total_amount => 100,
    p_date => '2026-12-05', p_user_id => auth.uid(), p_tenant_id => t())::text $$;
CREATE FUNCTION cogs(p_id text) RETURNS text LANGUAGE sql AS $$ SELECT num("totalCogs") FROM sales WHERE id = p_id $$;
-- one figure read after what stands before it in the statement (a plain subquery would not see it)
CREATE FUNCTION now_(q text) RETURNS text LANGUAGE plpgsql AS $$ DECLARE x text; BEGIN EXECUTE q INTO x; RETURN x; END $$;
CREATE FUNCTION want(what text, got text, expected text) RETURNS void LANGUAGE plpgsql AS $$ BEGIN
  IF got IS DISTINCT FROM expected THEN RAISE EXCEPTION E'FAIL %\ngot:      %\nexpected: %', what, got, expected; END IF; END $$;
-- the worked example. Flour: 30 in two batches and 10 no batch covers. Sugar: 4 in a batch and 6 not.
CREATE PROCEDURE example(x text) LANGUAGE plpgsql AS $$ BEGIN
  CALL item('Flour' || x, 40, 24, '{{10,20},{20,26}}');
  CALL item('Sugar' || x, 10, 45, '{{4,40}}');
  CALL item('Cake' || x, 10, 17, '{{10,17}}');
  CALL build('B' || x, 'Cake' || x, 50, jsonb_build_array(jsonb_build_array('Flour' || x, 25), jsonb_build_array('Sugar' || x, 6.5)), 137.5); END $$;

-- ── 1. the faults ──
CALL example('0');
SELECT want('1. cost at the cost price', done('B0'), '892.5 137.5 1030 20.6');
SELECT want('1. batches still open', pic('Flour0') || ' / ' || pic('Sugar0'), '15 @ 24 | 10 x 20, 20 x 26 / 3.5 @ 45 | 4 x 40');
SELECT want('1. old cost price', pic('Cake0'), '60 @ 17 | 10 x 17, 50 x 20.6');
SELECT sale('S0', 'Flour0', 12);
SELECT want('1. a later sale at the cost of flour long gone', cogs('S0'), '252');
INSERT INTO inventory_locations VALUES (loc('W2'), t(), 'New store', 'WAREHOUSE', NULL, '2026-06-01');
UPDATE inventory_locations SET name = 'Main' WHERE id = loc('W1');  -- now stored last: "any warehouse" takes the new store
CALL item('Salt0', 5, 2, '{{5,2}}');  CALL item('Brine0', NULL, 1);  CALL build('W0', 'Brine0', 1, '[["Salt0", 4]]');
SELECT want('1. counted in Main, taken from the other store', done('W0') || ' ' || pic('Salt0') || ' ' || now_($$SELECT string_agg(l.name || ' ' || b.quantity, ', ' ORDER BY l.name)
  FROM inventory_balances b JOIN inventory_locations l ON l.id = b.location_id WHERE product_id = 'Salt0'$$), '8 0 8 8 1 @ 2 | 5 x 2 Main 5, New store -4');
-- a recipe with one material on two lines, 3 and 4 for each one made
CREATE PROCEDURE twice(x text, p_out numeric, p_lines jsonb, p_qty numeric, p_rows jsonb, p_conv numeric DEFAULT NULL) LANGUAGE plpgsql AS $$
DECLARE m jsonb := (SELECT jsonb_agg(jsonb_build_array('Oil' || x, r)) FROM jsonb_array_elements(p_rows) r); BEGIN
  CALL item('Oil' || x, 100, 1);  UPDATE products SET conversion_factor = p_conv WHERE id = 'Oil' || x;  CALL item('Mix' || x, 0, 0);
  INSERT INTO bom VALUES (order_id('bom' || x), t(), 'Mix' || x, p_out);
  INSERT INTO bom_components SELECT order_id('bom' || x), t(), 'Oil' || x, (l ->> 0)::numeric, COALESCE(l ->> 1, 'BASE') FROM jsonb_array_elements(p_lines) l;
  CALL build('T' || x, 'Mix' || x, p_qty, m);
  UPDATE production_orders SET bom_id = order_id('bom' || x) WHERE id = order_id('T' || x); END $$;
CREATE FUNCTION edit_qty(x text, q numeric) RETURNS text LANGUAGE sql AS $$ SELECT set_production_order_qty(order_id('T' || x), t(), q) ->> 'materials_rescaled' $$;
CREATE FUNCTION rows_(x text) RETURNS text LANGUAGE sql AS $$ SELECT string_agg(num(qty_consumed), ' + ' ORDER BY created_at) || ' = ' || num(sum(qty_consumed)) FROM production_order_materials WHERE production_order_id = order_id('T' || x) $$;
CALL twice('0', 1, '[[3], [4]]', 2, '[6, 8]');
SELECT want('1. two lines, 2 changed to 5: 35 is needed', edit_qty('0', 5) || ': ' || rows_('0'), '2: 35 + 35 = 70');
-- 6 and 6 of the 10 in stock, each looked at alone
CALL twice('00', 1, '[[6], [6]]', 1, '[6, 6]');  UPDATE inventory_balances SET quantity = 10 WHERE product_id = 'Oil00';  DELETE FROM inventory_locations WHERE id = loc('W2');
SELECT want('1. 12 taken from 10', done('T00') || ' ' || pic('Oil00'), '12 0 12 12 0 @ 1 | none');
INSERT INTO inventory_locations VALUES (loc('W2'), t(), 'New store', 'WAREHOUSE', NULL, '2026-06-01');  UPDATE inventory_locations SET name = 'Main' WHERE id = loc('W1');
SQL
echo "ok 1  before: 892.50 of material at the cost price, used batches still open, the cake still at 17, 12 flour sold at 252; 4 taken from a store that holds none; a material on two lines doubled by Edit quantity, and 12 taken from 10"

M="$MIG/20270306_production_order_costs.sql"
O0=$($PSQL -c "$OTHERS")
$PSQL -1 -f "$M"
[ "$($PSQL -c "$OTHERS")" = "$O0" ] || die "2. another function changed"

$PSQL <<'SQL'
-- ── 2. the same order ──
CALL example('1');
-- flour 10 x 20 + 15 x 26 = 590; sugar 4 x 40 + 2.5 x 45 = 272.50; other 137.50; 1,000 for 50
SELECT want('2. cost', done('B1'), '862.5 137.5 1000 20');
SELECT want('2. the lines', (SELECT string_agg(raw_product_id || ' ' || num(line_cost) || ' ' || num(unit_cost_at_build), ', ' ORDER BY raw_product_id) FROM production_order_materials WHERE production_order_id = order_id('B1')), 'Flour1 590 23.6, Sugar1 272.5 41.923077');
SELECT want('2. the order', (SELECT concat_ws(' ', status, num(material_cost), num(other_cost), num(total_cost), num(unit_cost)) FROM production_orders WHERE id = order_id('B1')), 'COMPLETED 862.5 137.5 1000 20');
SELECT want('2. materials', pic('Flour1') || ' / ' || pic('Sugar1'), '15 @ 26 | 5 x 26 / 3.5 @ 45 | none');
SELECT want('2. finished: (10 x 17 + 50 x 20) / 60', pic('Cake1'), '60 @ 19.5 | 10 x 17, 50 x 20');
SELECT want('2. one batch', (SELECT string_agg(concat_ws(' ', num(qty_received), note, origin, cost_basis, manufacturing_date = current_date), ',') FROM product_batches WHERE product_id = 'Cake1' AND purchase_id IS NULL), '50 Manufactured PRODUCTION DERIVED t');
SELECT want('2. movements', (SELECT string_agg(concat_ws(' ', product_id, type, num(quantity), reason), ', ' ORDER BY product_id) FROM movement_log WHERE product_id IN ('Flour1', 'Sugar1', 'Cake1')),
  'Cake1 IN 50 Production output, Flour1 OUT 25 Production consume, Sugar1 OUT 6.5 Production consume');
SELECT want('2. no vehicle or bill rows', (SELECT count(*) FROM vehicle_stock_movements) || ' ' || (SELECT count(*) FROM sale_batch_consumption WHERE product_id LIKE '%1'), '0 0');
DO $$ BEGIN PERFORM sale('S1', 'Cake1', 15), sale('S2', 'Flour1', 12); END $$;
SELECT want('2. sale of the cake: 10 x 17 + 5 x 20', cogs('S1') || ' ' || pic('Cake1'), '270 45 @ 19.5 | 45 x 20');
SELECT want('2. sale of flour: 5 x 26 + 7 at 26', cogs('S2') || ' ' || pic('Flour1'), '312 3 @ 26 | none');
SQL
echo "ok 2  after: 862.50 of material, 1,000 in all, 20 each; flour 15 at 26, cake 60 at 19.50; then 15 cakes cost 270 and 12 flour 312, sale code unchanged"

$PSQL <<'SQL'
-- ── 3. ──
CALL item('A1', 8, 12.5);  CALL item('A2', NULL, 0);  CALL build('A', 'A2', 4, '[["A1", 8]]');
SELECT want('3. no batch: all at the cost price', done('A') || ' ' || pic('A1') || ' ' || pic('A2'), '100 0 100 25 0 @ 12.5 | none 4 @ 25 | 4 x 25');
CALL item('Z1', 5, NULL);  CALL item('Z2', 0, 9);  CALL build('Z', 'Z2', 5, '[["Z1", 5]]');
SELECT want('3. no cost known', done('Z') || ' ' || pic('Z2'), '0 0 0 0 5 @ 0 | 5 x 0');
-- 0.3 in stock as 0.1 + 0.2; 1.111 x 3.3333 + 0.2 x 7.77
CALL item('D1', 0, 5, '{{1.111,3.3333},{0.5,7.77}}');  UPDATE inventory_balances SET quantity = 0.1::float8 + 0.2::float8 + 1.011 WHERE product_id = 'D1';
CALL item('D2', 0, 1);  CALL build('D', 'D2', 3, '[["D1", 1.311]]', 0.01);
SELECT want('3. decimals', done('D') || ' ' || now_($$SELECT num(sum(qty_remaining * unit_cost)) FROM product_batches WHERE product_id = 'D2'$$) || ' ' || pic('D1'), '5.257296 0.01 5.267296 1.755765 5.267296 0 @ 7.77 | 0.3 x 7.77');
-- half a box of 12 for each one, planned 10 and changed to 4: 24 taken
CALL item('U1', 100, 1, '{{20,1},{80,2}}');  UPDATE products SET conversion_factor = 12 WHERE id = 'U1';  CALL item('U2', 0, 0);
INSERT INTO bom VALUES (order_id('ubom'), t(), 'U2', 1);  INSERT INTO bom_components VALUES (order_id('ubom'), t(), 'U1', 0.5, 'SECONDARY');
CALL build('U', 'U2', 10, '[["U1", 60]]');  UPDATE production_orders SET bom_id = order_id('ubom') WHERE id = order_id('U');
DO $$ BEGIN PERFORM set_production_order_qty(order_id('U'), t(), 4); END $$;
SELECT want('3. second unit: 20 x 1 + 4 x 2', done('U') || ' ' || pic('U1') || ' ' || pic('U2'), '28 0 28 7 76 @ 2 | 76 x 2 4 @ 7 | 4 x 7');
-- one material on two lines: 3 + 4 from 5 x 10 and 5 x 20
CALL item('L1', 10, 15, '{{5,10},{5,20}}');  CALL item('L2', 0, 0);  CALL build('L', 'L2', 1, '[["L1", 3], ["L1", 4]]');
SELECT want('3. two lines', done('L') || ' ' || now_($$SELECT string_agg(num(line_cost), ' ' ORDER BY created_at) FROM production_order_materials WHERE production_order_id = order_id('L')$$) || ' ' || pic('L1'), '90 0 90 90 30 60 3 @ 20 | 3 x 20');
-- made partly from itself (a mix topped up)
CALL item('X', 10, 5, '{{10,5}}');  CALL build('X', 'X', 10, '[["X", 6]]', 30);
SELECT want('3. from itself', done('X') || ' ' || pic('X'), '30 30 60 6 14 @ 5.7143 | 4 x 5, 10 x 6');
CALL item('N', 0, 0);  CALL build('N', 'N', 2, '[]', 50);
SELECT want('3. no materials', done('N') || ' ' || pic('N'), '0 50 50 25 2 @ 25 | 2 x 25');
-- deleted lines, costs and batches are not in it
CALL item('G1', 10, 3, '{{4,1},{6,3}}');  CALL item('G2', 0, 0);  CALL item('G3', 0, 0);  CALL build('G', 'G3', 1, '[["G1", 5], ["G2", 99], ["G1", 1]]', 10);
UPDATE production_order_materials SET deleted_at = now() WHERE production_order_id = order_id('G') AND qty_consumed IN (99, 1);
INSERT INTO production_costs VALUES (t(), order_id('G'), 1000, now());
UPDATE product_batches SET deleted_at = now(), qty_remaining = 0 WHERE product_id = 'G1' AND unit_cost = 1;
SELECT want('3. deleted rows', done('G') || ' ' || pic('G1'), '15 10 25 25 5 @ 3 | 1 x 3');
-- first to expire first, as in a sale
CALL item('E1', 10, 6, '{{5,4},{5,8}}');  UPDATE product_batches SET expiry_date = '2027-01-01' WHERE product_id = 'E1' AND unit_cost = 8;  CALL item('E2', 0, 0);  CALL build('E', 'E2', 1, '[["E1", 5]]');
SELECT want('3. expiry', done('E') || ' ' || pic('E1'), '40 0 40 40 5 @ 4 | 5 x 4');
-- a shop with no warehouse gets the one its first sale would make
DO $$ DECLARE s uuid := '00000000-0000-0000-0000-0000000000b3'; r jsonb; BEGIN
  PERFORM set_config('t.shop', s::text, true);
  INSERT INTO products (id, tenant_id, name) VALUES ('NW', s, 'NW');
  INSERT INTO production_orders (id, tenant_id, finished_product_id, qty_produced) VALUES (order_id('NW'), s, 'NW', 3);  INSERT INTO production_costs VALUES (s, order_id('NW'), 6);
  r := complete_production_order(order_id('NW'), s);
  PERFORM want('3. no warehouse', (r ->> 'success') || ' ' || pic('NW') || ' ' || (SELECT name FROM inventory_locations WHERE tenant_id = s), 'true 3 @ 2 | 3 x 2 Main Warehouse');
END $$;
SQL
echo "ok 3  no batch, no cost, decimals, second unit, two lines, from itself, no materials, deleted rows, expiry, no warehouse"

$PSQL <<'SQL'
-- ── 3b. a material on two lines, and Edit quantity ──
CALL twice('1', 1, '[[3], [4]]', 2, '[6, 8]');
SELECT want('3b. up to 5', edit_qty('1', 5) || ': ' || rows_('1'), '2: 15 + 20 = 35');
SELECT want('3b. down to 1', edit_qty('1', 1) || ': ' || rows_('1'), '2: 3 + 4 = 7');
SELECT want('3b. the same again', edit_qty('1', 1) || ': ' || rows_('1'), '0: 3 + 4 = 7');
SELECT want('3b. then completed', done('T1') || ' ' || pic('Oil1'), '7 0 7 7 93 @ 1 | none');
-- rows the old rule doubled are put right by the next change
CALL twice('2', 1, '[[3], [4]]', 5, '[35, 35]');
SELECT want('3b. doubled before', edit_qty('2', 2) || ': ' || rows_('2'), '2: 7 + 7 = 14');
-- three thirds of 1 for 3 made; 10 made: 3.3333.. in all, to 3 places
CALL twice('3', 9, '[[1], [1], [1]]', 3, '[0.333, 0.333, 0.333]');
SELECT want('3b. rounding', edit_qty('3', 10) || ': ' || rows_('3'), '3: 1.111 + 1.111 + 1.111 = 3.333');
SELECT want('3b. rounding, smaller than a row', edit_qty('3', 0.004) || ': ' || rows_('3'), '3: 0 + 0.001 + 0 = 0.001');
SELECT want('3b. and back', edit_qty('3', 3) || ': ' || rows_('3'), '1: 0 + 1 + 0 = 1');
-- half a box of 12 and 2 loose for each one: 8
CALL twice('4', 1, '[[0.5, "SECONDARY"], [2, "BASE"]]', 10, '[60, 20]', 12);
SELECT want('3b. second unit', edit_qty('4', 4) || ': ' || rows_('4'), '2: 24 + 8 = 32');
SELECT want('3b. second unit, up', edit_qty('4', 7.5) || ': ' || rows_('4'), '2: 45 + 15 = 60');
-- rows of nothing; rows not in the recipe any more; a deleted row
CALL twice('5', 1, '[[3], [4]]', 1, '[0, 0]');
SELECT want('3b. from nothing', edit_qty('5', 2) || ': ' || rows_('5'), '1: 14 + 0 = 14');
CALL twice('6', 1, '[[3], [4]]', 4, '[1, 2]');  UPDATE bom_components SET deleted_at = now() WHERE bom_id = order_id('bom6');
SELECT want('3b. not in the recipe: 3 x 6 / 4', edit_qty('6', 6) || ': ' || rows_('6'), '2: 1.5 + 3 = 4.5');
CALL twice('7', 1, '[[3], [4]]', 2, '[6, 8]');  UPDATE production_order_materials SET deleted_at = now() WHERE production_order_id = order_id('T7') AND qty_consumed = 8;
SELECT want('3b. a deleted row is left', edit_qty('7', 1) || ': ' || rows_('7'), '1: 7 + 8 = 15');
-- 6 and 6 of the 10 in stock are added together
CALL twice('8', 1, '[[6], [6]]', 1, '[6, 6]');  UPDATE inventory_balances SET quantity = 10 WHERE product_id = 'Oil8';
SELECT want('3b. short together', done('T8') || ' ' || pic('Oil8'), 'Not enough stock in Main: Oil8 needs 12 and has 10 there 10 @ 1 | none');
-- 500 made-up recipes of 1 to 4 lines, changed 3 times: always the recipe's total; one row: the old figure
DO $$ DECLARE n int; k int; q numeric; l jsonb; held jsonb; o numeric; bad text; BEGIN
  PERFORM setseed(0.206);
  FOR n IN 1..500 LOOP
    o := 1 + n % 5;
    SELECT jsonb_agg(jsonb_build_array(ROUND((random() * 5 + 0.001)::numeric, 3), CASE WHEN random() < 0.3 THEN 'SECONDARY' ELSE 'BASE' END)) INTO l FROM generate_series(1, 1 + n % 4);
    SELECT jsonb_agg(ROUND((random() * 3)::numeric, 3)) INTO held FROM generate_series(1, 1 + n % 4);
    CALL twice('r' || n, o, l, 1, held, 12);
    FOR k IN 1..3 LOOP
      q := ROUND((random() * 30 + 0.1)::numeric, k);
      PERFORM edit_qty('r' || n, q);
      SELECT string_agg(format('%s: %s for %s', n, s, w), '') INTO bad FROM (SELECT (SELECT sum(qty_consumed) FROM production_order_materials WHERE production_order_id = order_id('Tr' || n)) s,
        (SELECT ROUND(sum((x ->> 0)::numeric * CASE x ->> 1 WHEN 'SECONDARY' THEN 12 ELSE 1 END) * q / o, 3) FROM jsonb_array_elements(l) x) w,
        (SELECT min(qty_consumed) FROM production_order_materials WHERE production_order_id = order_id('Tr' || n)) low) z WHERE s <> w OR low < 0;
      IF bad IS NOT NULL THEN RAISE EXCEPTION 'FAIL 3b. %', bad; END IF;
    END LOOP;
  END LOOP;
END $$;
SQL
echo "ok 3b one material on two lines: Edit quantity up, down, to 3 places, second units: the rows add up to the recipe, 1,500 made-up changes too; short together is refused"

# ── 3c. where the stock is ──
# Before 20270309 a shop's stock could sit at a shared place with a fixed id (where the copy
# has one), or the shop has no place at all. The balance rows get their foreign key first.
$PSQL <<'SQL'
ALTER TABLE inventory_balances ADD FOREIGN KEY (location_id) REFERENCES inventory_locations(id) NOT VALID;
CREATE FUNCTION shared() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-000000000001'::uuid $$;
CREATE FUNCTION shop(n text) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT md5('shop ' || n)::uuid $$;
CREATE PROCEDURE new_shop(n text) LANGUAGE plpgsql AS $$ BEGIN
  PERFORM set_config('t.shop', shop(n)::text, true);
  INSERT INTO business_profile (tenant_id, block_negative_stock) VALUES (shop(n), true);
  INSERT INTO products (id, tenant_id, name, "costPrice") VALUES ('Flour ' || n, shop(n), 'Flour', 3), ('Bread ' || n, shop(n), 'Bread', 0); END $$;
CREATE FUNCTION add_stock(n text, q numeric, p_at uuid DEFAULT NULL) RETURNS void LANGUAGE sql AS $$
  SELECT adjust_inventory_atomic('Flour ' || n, p_at, q, 'Opening stock', 'u', shop(n), p_consume_batches => true, p_unit_cost => 3) $$;
-- 2 Bread from p_need Flour
CREATE FUNCTION bake(n text, p_order text, p_need numeric) RETURNS text LANGUAGE plpgsql AS $$ DECLARE r jsonb; BEGIN
  INSERT INTO production_orders (id, tenant_id, finished_product_id, qty_produced) VALUES (order_id(p_order), shop(n), 'Bread ' || n, 2);
  INSERT INTO production_order_materials (tenant_id, production_order_id, raw_product_id, qty_consumed) VALUES (shop(n), order_id(p_order), 'Flour ' || n, p_need);
  r := complete_production_order(order_id(p_order), shop(n));
  RETURN COALESCE(r ->> 'error', num((r ->> 'total_cost')::numeric)); END $$;
CREATE FUNCTION at_(n text) RETURNS text LANGUAGE sql AS $$ SELECT string_agg(concat_ws(' ', p.name, l.name, num(b.quantity::numeric)), ', ' ORDER BY p.name, l.name)
  FROM inventory_balances b JOIN products p ON p.id = b.product_id JOIN inventory_locations l ON l.id = b.location_id WHERE b.tenant_id = shop(n) $$;
CREATE FUNCTION sell_bread(n text, q numeric) RETURNS text LANGUAGE plpgsql AS $$ BEGIN
  INSERT INTO users VALUES (shop(n || ' owner')::text, shop(n), '{OWNER}') ON CONFLICT DO NOTHING;
  PERFORM process_sale('S' || gen_random_uuid(), p_items => jsonb_build_array(jsonb_build_object('id', 'Bread ' || n, 'quantity', q, 'name', 'Bread')), p_total_amount => 10, p_date => '2026-12-05', p_user_id => shop(n || ' owner'), p_tenant_id => shop(n));
  RETURN 'sold'; EXCEPTION WHEN check_violation THEN RETURN SQLERRM; END $$;

-- a) the shared place is there and all the stock is at it: the shop never had a warehouse
INSERT INTO inventory_locations (id, tenant_id, name, type) VALUES (shared(), shop('somebody else'), 'Shared', 'WAREHOUSE');
DO $$ BEGIN CALL new_shop('a');  PERFORM add_stock('a', 20);
  PERFORM want('3c. all at the shared place', bake('a', 'a1', 5) || ' / ' || now_($q$SELECT at_('a')$q$), '15 / Bread Main Warehouse 2, Flour Shared 15');
  PERFORM want('3c. the bread can be sold', sell_bread('a', 1) || ' / ' || now_($q$SELECT at_('a')$q$), 'sold / Bread Main Warehouse 1, Flour Shared 15');
  PERFORM want('3c. and it can bake again', bake('a', 'a2', 15) || ' / ' || now_($q$SELECT at_('a')$q$) || ' / ' || pic('Flour a'), '45 / Bread Main Warehouse 3, Flour Main Warehouse 0, Flour Shared 0 / 0 @ 3 | none');
  PERFORM want('3c. one warehouse', (SELECT count(*)::text FROM inventory_locations WHERE tenant_id = shop('a')), '1');
-- b) the warehouse was made after some stock was added: 3 at the shared place, 4 in it
  CALL new_shop('b');  PERFORM add_stock('b', 3);  INSERT INTO inventory_locations (tenant_id, name, type) VALUES (shop('b'), 'Godown', 'WAREHOUSE');  PERFORM add_stock('b', 4);
  PERFORM want('3c. some here, some there', now_($q$SELECT at_('b')$q$), 'Flour Godown 4, Flour Shared 3');
  PERFORM want('3c. short of both together', bake('b', 'b0', 8) || ' / ' || now_($q$SELECT at_('b')$q$), 'Not enough stock in Godown: Flour needs 8 and has 7 there / Flour Godown 4, Flour Shared 3');
  PERFORM want('3c. the shared place is used up first', bake('b', 'b1', 5) || ' / ' || now_($q$SELECT at_('b')$q$) || ' / ' || pic('Flour b'), '15 / Bread Godown 2, Flour Godown 2, Flour Shared 0 / 2 @ 3 | 2 x 3');
  PERFORM want('3c. what left is written down whole', (SELECT string_agg(num(quantity), ' + ' ORDER BY quantity DESC) FROM movement_log WHERE product_id = 'Flour b' AND reason = 'Production consume'), '3 + 2');
-- c) the shop whose own warehouse has that id: a place like any other
  PERFORM set_config('t.shop', shop('somebody else')::text, true);
  INSERT INTO products (id, tenant_id, name, "costPrice") VALUES ('Flour somebody else', shop('somebody else'), 'Flour', 3), ('Bread somebody else', shop('somebody else'), 'Bread', 0);
  INSERT INTO inventory_locations (tenant_id, name, type, created_at) VALUES (shop('somebody else'), 'Older', 'WAREHOUSE', '2020-01-01');
  PERFORM add_stock('somebody else', 6, shared());
  PERFORM want('3c. its owner has it as a second store', bake('somebody else', 'c1', 5), 'Not enough stock in Older: Flour needs 5 and has 0 there (6 more in other places). Move what is missing to Older first (Inventory, Transfer stock), then complete it again.');
  PERFORM want('3c. after the move', now_(format($q$UPDATE inventory_balances SET location_id = (SELECT id FROM inventory_locations WHERE name = 'Older') WHERE tenant_id = %L RETURNING 'moved'$q$, shop('somebody else'))) || ' ' || bake('somebody else', 'c2', 5), 'moved 15');
END $$;
-- d) no shared place, as on production, and a shop with no warehouse: words, not a foreign key error
DELETE FROM inventory_balances WHERE location_id = shared();  DELETE FROM inventory_locations WHERE id = shared();
DO $$ DECLARE b text; BEGIN CALL new_shop('d');  b := (SELECT count(*) FROM inventory_locations) || ' ' || (SELECT count(*) FROM inventory_balances);
  PERFORM want('3c. nothing in stock', bake('d', 'd1', 5), 'Not enough stock in the main store: Flour needs 5 and has 0 there');
  PERFORM want('3c. no place made, no row', (SELECT count(*) FROM inventory_locations) || ' ' || (SELECT count(*) FROM inventory_balances), b);
  INSERT INTO inventory_locations (tenant_id, name, type) VALUES (shop('d'), 'Main Warehouse', 'WAREHOUSE');  PERFORM add_stock('d', 5);
  PERFORM want('3c. then with stock', bake('d', 'd2', 5) || ' ' || sell_bread('d', 2) || ' / ' || now_($q$SELECT at_('d')$q$), '15 sold / Bread Main Warehouse 0, Flour Main Warehouse 0');
-- e) the oldest warehouse is deleted: the oldest of the others. What is still in the deleted one is not taken.
  CALL new_shop('e');  INSERT INTO inventory_locations (id, tenant_id, name, type, created_at, deleted_at) VALUES (shop('e old'), shop('e'), 'Closed', 'WAREHOUSE', '2020-01-01', now()),
    (shop('e new'), shop('e'), 'Open', 'WAREHOUSE', '2021-01-01', NULL), (shop('e newer'), shop('e'), 'Newest', 'WAREHOUSE', '2022-01-01', NULL);
  PERFORM add_stock('e', 7, shop('e new')), add_stock('e', 1, shop('e old'));
  PERFORM want('3c. the oldest is deleted', bake('e', 'e1', 5) || ' / ' || now_($q$SELECT at_('e')$q$), '15 / Bread Open 2, Flour Closed 1, Flour Open 2');
  PERFORM want('3c. short in the open one', bake('e', 'e2', 3), 'Not enough stock in Open: Flour needs 3 and has 2 there (1 more in other places). Move what is missing to Open first (Inventory, Transfer stock), then complete it again.');
-- f) no other: the deleted one, and none is made
  CALL new_shop('f');  INSERT INTO inventory_locations (id, tenant_id, name, type, deleted_at) VALUES (shop('f old'), shop('f'), 'Closed', 'WAREHOUSE', now());  PERFORM add_stock('f', 7, shop('f old'));
  PERFORM want('3c. only a deleted one', bake('f', 'f1', 5) || ' / ' || now_($q$SELECT at_('f')$q$) || ' / ' || (SELECT count(*) FROM inventory_locations WHERE tenant_id = shop('f')), '15 / Bread Closed 2, Flour Closed 2 / 1');
END $$;
SQL
echo "ok 3c stock at the shared place, some there and some in the warehouse, no place at all, the oldest warehouse deleted: the build completes or says why, the bread can be sold, no foreign key error"

$PSQL <<'SQL'
-- ── 4. ──
CREATE FUNCTION allrows() RETURNS text LANGUAGE sql AS $$
  SELECT md5(concat((SELECT string_agg(x::text, '' ORDER BY id) FROM products x), (SELECT string_agg(x::text, '' ORDER BY id) FROM product_batches x), (SELECT string_agg(x::text, '' ORDER BY id) FROM inventory_balances x),
    (SELECT string_agg(x::text, '' ORDER BY id) FROM production_orders x), (SELECT string_agg(x::text, '' ORDER BY id) FROM production_order_materials x), (SELECT count(*) FROM movement_log), (SELECT count(*) FROM inventory_locations))) $$;
CALL item('R1', 10, 2, '{{10,2}}');  CALL item('R2', 1.5, 2);  CALL item('R3', 0, 0);
INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity) VALUES (loc('W2'), 'R2', t(), 20);
CALL build('R', 'R3', 1, '[["R1", 6], ["R2", 2], ["R1", 5]]');  CALL build('Rok', 'R3', 1, '[["R1", 6]]');  CALL build('Rq', 'R3', 0, '[["R1", 1]]');
CALL build('Rdel', 'R3', 1, '[["R1", 1]]');  UPDATE production_orders SET deleted_at = now() WHERE id = order_id('Rdel');
CALL build('Rcan', 'R3', 1, '[["R1", 1]]');  UPDATE production_orders SET status = 'CANCELLED' WHERE id = order_id('Rcan');
CALL item('R4', NULL, 1);  CALL build('Rrow', 'R4', 1, '[["R4", 1], ["R1", 1]]');  -- no stock row: none is left behind
CALL build('Rnone', 'nothing', 1, '[["R1", 1]]');
INSERT INTO products (id, tenant_id, name) VALUES ('Rother', '00000000-0000-0000-0000-0000000000b2', 'x');  CALL build('Rother', 'Rother', 1, '[["R1", 1]]');  CALL build('Rmat', 'R3', 1, '[["Rother", 1]]');
DO $$ DECLARE c record; b text := allrows(); s text; BEGIN
  FOR c IN SELECT * FROM (VALUES ('R', 'Not enough stock in Main: R1 needs 11 and has 10 there; R2 needs 2 and has 1.5 there (20 more in other places). Move what is missing to Main first (Inventory, Transfer stock), then complete it again.'), ('Rq', 'Quantity produced must be greater than 0'),
      ('Rdel', 'Production order not found'), ('nope', 'Production order not found'), ('Rnone', 'The item this order makes was not found'), ('Rother', 'The item this order makes was not found'),
      ('Rcan', 'Order is cancelled'), ('Rrow', 'Not enough stock in Main: R4 needs 1 and has 0 there'),
      ('Rmat', 'Not enough stock in Main: a material needs 1 and has 0 there')) v(n, says) LOOP
    PERFORM want('4. ' || c.n, done(c.n), c.says);
  END LOOP;
  FOREACH s IN ARRAY ARRAY['00000000-0000-0000-0000-0000000000b2', 'none'] LOOP
    BEGIN PERFORM set_config('t.shop', s, true);  PERFORM done('Rok');  RAISE EXCEPTION 'FAIL 4. caller % accepted', s;
    EXCEPTION WHEN raise_exception THEN IF SQLERRM <> 'Access denied' THEN RAISE; END IF; END;
  END LOOP;
  PERFORM set_config('t.shop', t()::text, true);
  PERFORM want('4. nothing written', allrows(), b);
  PERFORM want('4. then it goes', done('Rok'), '12 0 12 12');
  b := allrows();
  PERFORM want('4. a second time', done('Rok') || ' ' || done('B1'), 'Order already completed Order already completed');
  PERFORM want('4. nothing more written', allrows(), b);
END $$;
SQL
echo "ok 4  9 refusals, another shop's caller and one with no shop: nothing written, every shortage named; a second completion writes nothing"

$PSQL <<'SQL'
-- ── 5. ──
DO $$ DECLARE n int; k int; j int; q numeric; mats jsonb; before jsonb; r jsonb; bad text; went int := 0; part int := 0; BEGIN
  PERFORM setseed(0.306);
  FOR k IN 1..12 LOOP CALL item('K' || k, 0, 10 + k); END LOOP;
  FOR n IN 1..600 LOOP
    -- a purchase of each now and then (a batch), a count without one, a sale
    FOR k IN 1..12 LOOP
      IF random() < 0.35 THEN
        q := ROUND((1 + random() * 20)::numeric, 3);
        UPDATE inventory_balances SET quantity = quantity + q WHERE product_id = 'K' || k AND location_id = loc('W1');
        IF random() < 0.8 THEN
          INSERT INTO product_batches (product_id, tenant_id, purchase_id, unit_cost, qty_received, qty_remaining, received_date, origin) VALUES ('K' || k, t(), 'P', ROUND((5 + random() * 30)::numeric, 4), q, q, '2026-11-01', 'PURCHASE');
          PERFORM recompute_product_cost(t(), 'K' || k);
        END IF;
      END IF;
    END LOOP;
    SELECT jsonb_agg(jsonb_build_array('K' || x, ROUND((0.5 + random() * 9)::numeric, 3))) INTO mats FROM (SELECT 1 + floor(random() * 6)::int AS x FROM generate_series(1, 1 + n % 4)) z;
    CALL build('K' || n, 'K' || (7 + n % 6), 1 + n % 7, mats, ROUND((random() * 40)::numeric, 2));
    SELECT jsonb_object_agg(p.id, jsonb_build_object('stock', stock, 'cost', "costPrice", 'qty', (SELECT COALESCE(sum(qty_remaining), 0) FROM product_batches WHERE product_id = p.id),
      'value', (SELECT COALESCE(sum(qty_remaining * unit_cost), 0) FROM product_batches WHERE product_id = p.id))) INTO before FROM products p WHERE id LIKE 'K%';
    DELETE FROM movement_log WHERE product_id LIKE 'K%';  -- its ids are a second and 5 hex digits: 600 in one transaction would clash
    r := complete_production_order(order_id('K' || n), t());
    IF NOT (r ->> 'success')::boolean THEN CONTINUE; END IF;
    went := went + 1;
    -- each material: value that left the batches + what they did not cover x its cost price
    SELECT string_agg(format('%s %s: %s not %s', n, m.id, m.line, m.want), '; ') INTO bad FROM (
      SELECT z.*, (before -> id ->> 'value')::numeric - now_value + (used - ((before -> id ->> 'qty')::numeric - now_qty)) * (before -> id ->> 'cost')::numeric AS want FROM (
        SELECT raw_product_id AS id, sum(qty_consumed) AS used, sum(line_cost) AS line,
          (SELECT COALESCE(sum(qty_remaining), 0) FROM product_batches WHERE product_id = raw_product_id) AS now_qty,
          (SELECT COALESCE(sum(qty_remaining * unit_cost), 0) FROM product_batches WHERE product_id = raw_product_id) AS now_value
        FROM production_order_materials WHERE production_order_id = order_id('K' || n) GROUP BY 1) z) m WHERE abs(m.line - m.want) > 1e-9;
    IF bad IS NOT NULL THEN RAISE EXCEPTION 'FAIL 5. %', bad; END IF;
    SELECT string_agg(id, ' ') INTO bad FROM (SELECT p.id FROM products p JOIN (SELECT raw_product_id, sum(qty_consumed) u FROM production_order_materials WHERE production_order_id = order_id('K' || n) GROUP BY 1) m ON m.raw_product_id = p.id
       WHERE abs(p.stock - (before -> p.id ->> 'stock')::numeric + m.u) > 1e-6
          OR LEAST(u, (before -> p.id ->> 'qty')::numeric) <> (before -> p.id ->> 'qty')::numeric - (SELECT COALESCE(sum(qty_remaining), 0) FROM product_batches WHERE product_id = p.id)
          OR p."costPrice" IS DISTINCT FROM COALESCE((SELECT ROUND(sum(qty_remaining * unit_cost) / NULLIF(sum(qty_remaining), 0), 4) FROM product_batches WHERE product_id = p.id AND qty_remaining > 0), (before -> p.id ->> 'cost')::numeric)) z;
    IF bad IS NOT NULL THEN RAISE EXCEPTION 'FAIL 5. order %: stock, batches or cost price of %', n, bad; END IF;
    -- the order adds up, and the finished batch carries all of it
    SELECT string_agg(o.id::text, ' ') INTO bad FROM production_orders o WHERE o.id = order_id('K' || n) AND (abs(o.material_cost - (SELECT sum(line_cost) FROM production_order_materials WHERE production_order_id = o.id)) > 1e-9
       OR o.total_cost <> o.material_cost + o.other_cost OR abs(o.total_cost - o.unit_cost * o.qty_produced) > 1e-9
       OR NOT EXISTS (SELECT 1 FROM product_batches b WHERE b.product_id = o.finished_product_id AND b.unit_cost = o.unit_cost AND b.qty_received = o.qty_produced AND b.origin = 'PRODUCTION'));
    IF bad IS NOT NULL THEN RAISE EXCEPTION 'FAIL 5. order % does not add up', n; END IF;
    IF EXISTS (SELECT 1 FROM jsonb_each(before) e WHERE (e.value ->> 'qty')::numeric < (e.value ->> 'stock')::numeric) THEN part := part + 1; END IF;
  END LOOP;
  IF went < 200 OR part < 100 THEN RAISE EXCEPTION 'FAIL 5. only % orders went through, % with stock no batch covers: this proves little', went, part; END IF;
  -- the finished items were only ever made, never sold: stock at cost price (the stock report) = their batches, to the rounding of the cost price
  SELECT string_agg(p.id || ' ' || pic(p.id), '; ') INTO bad FROM products p WHERE p.id IN ('K7', 'K8', 'K9', 'K10', 'K11', 'K12')
    AND (SELECT bool_and(origin = 'PRODUCTION') FROM product_batches WHERE product_id = p.id)
    AND abs(p.stock * p."costPrice" - (SELECT sum(qty_remaining * unit_cost) FROM product_batches WHERE product_id = p.id)) > p.stock * 0.00005 + 0.001;
  IF bad IS NOT NULL THEN RAISE EXCEPTION 'FAIL 5. report: %', bad; END IF;
END $$;
SQL
echo "ok 5  600 made-up orders: each line = what left the batches + the rest at the cost price; stock, open batches, cost prices and totals agree"

# race NAME FIRST SECOND: FIRST holds its rows for 1.5 s; SECOND must wait for it
race() {
  $PSQL -c "BEGIN; $2; SELECT pg_sleep(1.5); COMMIT;" > "$DIR/a" 2>&1 & A=$!
  sleep 0.5
  $PSQL -c "$3" > "$DIR/b" 2>&1 & B=$!
  sleep 0.5
  [ "$($PSQL -c "SELECT count(*) FROM pg_stat_activity WHERE wait_event_type = 'Lock'")" = 1 ] || die "6. $1: the second did not wait: $(cat "$DIR/b")"
  wait "$A" || die "6. $1: $(cat "$DIR/a")"
  wait "$B" || die "6. $1: $(cat "$DIR/b")"
}
is() { GOT=$($PSQL -c "SELECT $2"); [ "$GOT" = "$3" ] || die "6. $1: got $GOT, expected $3"; }
for i in 1 2 3 4 5; do $PSQL -c "CALL item('Q$i', 20, 15, '{{10,10},{10,20}}')" -c "CALL item('T$i', 0, 0)" -c "CALL build('Q$i', 'T$i', 6, '[[\"Q$i\", 12]]')"; done
$PSQL -c "CALL item('T2b', 0, 0)" -c "CALL build('Q2b', 'T2b', 1, '[[\"Q2\", 12]]')" -c "CALL build('Q2c', 'T2b', 2, '[[\"Q2\", 8]]')"
race "the same order twice" "SELECT done('Q1')" "SELECT done('Q1')"
is "the same order twice" "pic('Q1') || ' ' || pic('T1') || ' ' || (SELECT count(*) FROM movement_log WHERE product_id IN ('Q1', 'T1')) || ' $(cat "$DIR/b")'" "8 @ 20 | 8 x 20 6 @ 23.3333 | 6 x 23.333333 2 Order already completed"
race "two orders, stock for one" "SELECT done('Q2')" "SELECT done('Q2b')"
is "two orders, stock for one" "pic('Q2') || ' $(cat "$DIR/b")'" "8 @ 20 | 8 x 20 Not enough stock in Main: Q2 needs 12 and has 8 there"
is "the smaller one still goes" "done('Q2c') || ' ' || pic('Q2')" "160 0 160 80 0 @ 20 | none"
race "a sale, then the order" "SELECT sale('SQ3', 'Q3', 5)" "SELECT done('Q3')"
is "a sale, then the order: 5 x 10 + 7 x 20" "cogs('SQ3') || ' $(cat "$DIR/b") ' || pic('Q3')" "50 190 0 190 31.666667 3 @ 20 | 3 x 20"
race "the order, then a sale" "SELECT done('Q4')" "SELECT sale('SQ4', 'Q4', 5)"
is "the order, then a sale" "cogs('SQ4') || ' ' || pic('Q4')" "100 3 @ 20 | 3 x 20"
race "the order, then a new quantity" "SELECT done('Q5')" "SELECT set_production_order_qty(order_id('Q5'), t(), 3) ->> 'error'"
is "the order, then a new quantity" "'$(cat "$DIR/b") ' || pic('T5')" "Order already completed 6 @ 23.3333 | 6 x 23.333333"
# a finished item with no stock row yet, sold as its build completes. The sale has made the row and
# not yet touched the item (a trigger holds it there for 1 s): each must not hold what the other needs.
$PSQL <<'SQL'
CREATE FUNCTION wait_here() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN IF current_setting('t.slow', true) = '1' THEN PERFORM pg_sleep(1); END IF; RETURN NULL; END $$;
CREATE TRIGGER a_wait AFTER INSERT ON inventory_balances FOR EACH ROW EXECUTE FUNCTION wait_here();
SQL
for i in 1 2; do $PSQL -c "CALL item('N$i', 10, 3)" -c "CALL item('New$i', NULL, 0)" -c "CALL build('N$i', 'New$i', 4, '[[\"N$i\", 5]]')"; done
for pair in "1 SELECT sale('SN1','New1',1) SELECT done('N1')" "2 SELECT done('N2') SELECT sale('SN2','New2',1)"; do
  i=${pair%% *}; rest=${pair#* }; first=${rest%% SELECT*}; second="SELECT${rest#* SELECT}"
  $PSQL -c "SET t.slow = '1'" -c "$first" > "$DIR/a" 2>&1 & A=$!
  sleep 0.4
  $PSQL -c "$second" > "$DIR/b" 2>&1 & B=$!
  wait "$A" || die "6. new item $i: $(cat "$DIR/a")"
  wait "$B" || die "6. new item $i: $(cat "$DIR/b")"
done
is "sold before its build ended (a sale stops at 0), and after" "pic('New1') || ' / ' || pic('New2')" "4 @ 3.75 | 4 x 3.75 / 3 @ 3.75 | 3 x 3.75"
$PSQL -c "DROP TRIGGER a_wait ON inventory_balances"
for i in $(seq 1 60); do $PSQL -c "CALL item('G${i}m', 10, 3)" -c "CALL item('G${i}n', NULL, 0)" -c "CALL build('G$i', 'G${i}n', 4, '[[\"G${i}m\", 5]]')"; done
BADN=0
for i in $(seq 1 60); do
  $PSQL -c "SELECT done('G$i')" > "$DIR/a" 2>&1 & A=$!
  $PSQL -c "SELECT sale('SG$i', 'G${i}n', 1)" > "$DIR/b" 2>&1 & B=$!
  wait "$A" || BADN=$((BADN + 1));  wait "$B" || BADN=$((BADN + 1))
done
[ "$BADN" = 0 ] || die "6. $BADN of 60 pairs lost one: $(cat "$DIR/a" "$DIR/b")"
is "each of the 60 done and sold" "count(*) FROM products WHERE id ~ '^G[0-9]+n' AND stock IN (3, 4)" "60"
# a brand-new material, bought twice as a build uses it. The first purchase holds its new row; the
# build and the second purchase start meanwhile, in both orders. When the first ends, the second has the
# row and wants the item: the build must not have the item and want the row.
buy() { echo "SELECT adjust_inventory_atomic('$1', loc('W1'), $2, 'Purchase', 'u', t(), p_consume_batches => true, p_unit_cost => 3)"; }
for i in $(seq 1 12); do
  $PSQL -c "CALL item('H${i}m', NULL, 3)" -c "CALL item('H${i}n', NULL, 0)" -c "CALL build('H$i', 'H${i}n', 4, '[[\"H${i}m\", 6]]')"
  $PSQL -c "BEGIN; $(buy "H${i}m" 10); SELECT pg_sleep(0.9); COMMIT;" > "$DIR/a" 2>&1 & A=$!
  sleep 0.3
  if [ $((i % 2)) = 0 ]; then
    $PSQL -c "SELECT done('H$i')" > "$DIR/b" 2>&1 & B=$!;  sleep 0.2;  $PSQL -c "$(buy "H${i}m" 5)" > "$DIR/c" 2>&1 & C=$!
  else
    $PSQL -c "$(buy "H${i}m" 5)" > "$DIR/c" 2>&1 & C=$!;  sleep 0.2;  $PSQL -c "SELECT done('H$i')" > "$DIR/b" 2>&1 & B=$!
  fi
  wait "$A" || die "6. new material $i: $(cat "$DIR/a")"
  wait "$B" || die "6. new material $i, the build: $(cat "$DIR/b")"
  wait "$C" || die "6. new material $i, the second purchase: $(cat "$DIR/c")"
  is "new material $i" "pic('H${i}m') || ' / ' || pic('H${i}n')" "9 @ 3 | 4 x 3, 5 x 3 / 4 @ 4.5 | 4 x 4.5"
done
echo "ok 6  two connections, 5 races and a new item sold as its build completes (both ways round, then 60 pairs at once), and a new material bought twice as a build uses it (12 times): the later one waits; one completion, no batch used twice"

[ "$($PSQL -c "SELECT DISTINCT provolatile, prosecdef, proconfig, proacl FROM pg_proc WHERE proname IN ('complete_production_order', 'set_production_order_qty')")" = 'v|t|{search_path=public}|{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}' ] || die "7. settings or grants"
B1=$($PSQL -c "$BODY");  $PSQL -1 -f "$M";  [ "$($PSQL -c "$BODY")" = "$B1" ] || die "7. second run"
CHECK=$($PSQL -f "$HERE/production_order_costs_check.sql");  case "$CHECK" in "$(echo "$B1" | tr ' ' '|')|1|t|{search_path=public}|"*"|f|"*) ;; *) die "7. check file: $CHECK";; esac
$PSQL -1 -f "$HERE/production_order_costs_undo.sql"
[ "$($PSQL -c "$BODY")" = "$LIVE" ] || die "7. undo"
$PSQL -1 -f "$HERE/production_order_costs_undo.sql" > "$DIR/twice" 2>&1 && die "7. undone twice"
for f in complete_production_order set_production_order_qty recompute_product_cost; do
  $PSQL -c "CREATE TABLE keep AS SELECT pg_get_functiondef('$f'::regproc) d" -c "DO \$x\$ BEGIN EXECUTE replace((SELECT d FROM keep), 'BEGIN', 'BEGIN  -- other'); END \$x\$"
  $PSQL -1 -f "$M" > "$DIR/other" 2>&1 && die "7. it ran over another $f"
  grep -qi 'nothing changed' "$DIR/other" || die "7. $(cat "$DIR/other")"
  $PSQL -c "DO \$x\$ BEGIN EXECUTE (SELECT d FROM keep); END \$x\$" -c "DROP TABLE keep"
done
[ "$($PSQL -c "SELECT DISTINCT proacl FROM pg_proc WHERE proname IN ('complete_production_order', 'set_production_order_qty')")" = '{postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres}' ] || die "7. grants after the undo"
echo "ok 7  grants and settings kept, no other function changed, run twice, stops on another body, undone exactly"
echo "ALL OK"
