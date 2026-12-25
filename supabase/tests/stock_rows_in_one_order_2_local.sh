#!/bin/sh
# 20270272 on a throwaway local Postgres 17, never on Supabase: purchases, purchase
# returns, voids, unvoids, undone returns and production take the stock rows in the
# sale's order. The database and the first 26 pairs of kinds are those of
# stock_rows_in_one_order_local.sh, cut out of it at its section marks.
#
#   1. the six are production's bodies (md5)
#   2. two calls at once on the same two products, 300 times for each of 95 pairs of
#      kinds: deadlocks with 20270262 and 20270265, and with this one
#   3. the migration: wants 20270265 first and production's bodies, run twice, grants kept
#   4. 2,500 made-up operations one after another: the same rows and the same answers
#   5. pairs again: every unit counted once
#   6. undone: the bodies as they were
#
#   supabase/tests/stock_rows_in_one_order_2_local.sh     (about 6 minutes)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54363).
eval "$(awk '/^# ---- 1\. production/ { exit } /^SETUP=/ { on = 1 } on' "$(dirname "$0")/stock_rows_in_one_order_local.sh")"

# ---- 1. the six functions
{ echo 'SET client_min_messages = warning;'
  def reverse_sales_return 20270161_void_restores_only_unreturned.sql
  closed "reverse_sales_return(text, uuid)"
  block 2 20270189_return_with_refund.sql;  block 2 20270194_return_restocks_bill_location.sql;  block 2 20270196_return_undo_retires_batch.sql
} > "$DIR/undo.sql"
$PSQL -f "$DIR/undo.sql" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -v j="$(cat "$REF/prod-tables.json")" <<'SQL'
SET client_min_messages = warning;
CREATE TEMP TABLE j AS SELECT :'j'::jsonb -> 'tables' AS t;
DO $$ DECLARE k text; r record; BEGIN
  FOREACH k IN ARRAY '{purchases,suppliers,purchase_returns}'::text[] LOOP
    EXECUTE (SELECT format('CREATE TABLE public.%I (%s)', k, string_agg(format('%I %s %s %s', c ->> 'name', replace(c ->> 'type', 'ARRAY', 'text[]'),
        CASE WHEN c ->> 'default' ~ 'nextval|current_tenant' THEN '' ELSE 'DEFAULT ' || (c ->> 'default') END, CASE WHEN NOT (c ->> 'nullable')::boolean THEN 'NOT NULL' END), ', ' ORDER BY o))
      FROM j, jsonb_array_elements(t -> k -> 'columns') WITH ORDINALITY x(c, o));
    FOR r IN SELECT c ->> 'name' AS name, c ->> 'def' AS def FROM j, jsonb_array_elements(t -> k -> 'constraints') c WHERE c ->> 'kind' IN ('primary key', 'unique') LOOP
      EXECUTE format('ALTER TABLE public.%I ADD CONSTRAINT %I %s', k, r.name, r.def); END LOOP;
  END LOOP;
END $$;
ALTER TABLE purchases ADD COLUMN IF NOT EXISTS prices_include_gst boolean, ADD COLUMN IF NOT EXISTS round_off numeric;
CREATE TABLE production_orders (id uuid PRIMARY KEY, tenant_id uuid, finished_product_id text, qty_produced numeric, status text, material_cost numeric, other_cost numeric, total_cost numeric, unit_cost numeric);
CREATE TABLE production_order_materials (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), production_order_id uuid, raw_product_id text, qty_consumed numeric, unit_cost_at_build numeric, line_cost numeric);
CREATE TABLE production_costs (production_order_id uuid, amount numeric);
CREATE INDEX ON production_order_materials (production_order_id);
SQL
$PSQL -f "$HERE/stock_rows_in_one_order_2_bodies.sql" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"
SIX="'process_purchase', 'process_purchase_return', 'void_sale', 'unvoid_sale', 'reverse_sales_return', 'complete_production_order'"
BODIES="SELECT proname, md5(prosrc) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ($SIX) ORDER BY 1"
M="$MIG/20270272_stock_rows_in_one_order_2.sql"
sed -n "s/^    ([1-6], '\([a-z_]*\)', '\([0-9a-f]\{32\}\)',$/\1|\2/p" "$M" | LC_ALL=C sort -t'|' -k1,1 > "$DIR/live"
$PSQL -c "$BODIES" > "$DIR/here"
[ "$(wc -l < "$DIR/live")" -eq 6 ] && cmp -s "$DIR/live" "$DIR/here" || die "1. not production's bodies: $(diff "$DIR/live" "$DIR/here")"
for f in process_purchase process_purchase_return complete_production_order; do closed $f | $PSQL; done
echo "ok 1  the six are production's bodies"

$PSQL <<'SQL'
-- a rate: a returned line without one is not kept, and undoing that return leaves the shelf as it is
CREATE OR REPLACE FUNCTION li(p text, q numeric DEFAULT 1) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$ SELECT jsonb_build_object('id', p, 'quantity', q, 'name', p, 'rate', 10) $$;
CREATE FUNCTION oid_of(n bigint) RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT md5('o' || n)::uuid $$;
ALTER FUNCTION pair_turn RENAME TO pair_turn0;
CREATE FUNCTION pair_turn() RETURNS void LANGUAGE plpgsql AS $$
DECLARE n bigint := nextval('turn'); me text; p text := 'P' || n / 2 % 60; r jsonb; BEGIN
  SELECT CASE WHEN n % 2 = 0 THEN one ELSE two END INTO me FROM pair;
  WHILE (SELECT last_value FROM turn) < n / 2 * 2 + 1 LOOP EXIT WHEN clock_timestamp() > now() + interval '2 seconds'; END LOOP;   -- both start together
  CASE me
    WHEN 'sale' THEN PERFORM sale('S' || n, mix(n, 0));
    WHEN 'dispatch' THEN PERFORM dispatch_sale('D' || n, u());
    WHEN 'return' THEN PERFORM ret('RT' || n, 'V' || n, mix(n, 0));
    WHEN 'edit' THEN PERFORM edit('E' || n, mix(n, 0));
    WHEN 'trip' THEN PERFORM trip('T' || n, mix(n, 0));
    WHEN 'load' THEN PERFORM transfer_inventory_atomic(p, w(), van(), 1, t(), 'x');
    WHEN 'unload' THEN PERFORM transfer_inventory_atomic(p, van(), w(), 1, t(), 'x');
    WHEN 'count' THEN PERFORM adjust_inventory_atomic(p, w(), 1, 'c', 'x', t(), p_consume_batches => true);
    WHEN 'void' THEN PERFORM void_sale('X' || n, 'x', u());
    WHEN 'unvoid' THEN PERFORM unvoid_sale('U' || n, NULL, u());
    WHEN 'undo' THEN PERFORM reverse_sales_return('QR' || n, t());
    WHEN 'purchase' THEN PERFORM process_purchase('PU' || n, p, 5, 50, NULL, 'CASH', '2026-12-05', 'x', u()::text, w(), t());
    WHEN 'preturn' THEN PERFORM process_purchase_return('PR' || n, t(), NULL, NULL, 'x', p, p, 1, 5, 5, 'x', '2026-12-05', w());
    WHEN 'make' THEN r := complete_production_order(oid_of(n), t());  IF NOT (r ->> 'success')::boolean THEN RAISE EXCEPTION '%', r; END IF;
  END CASE;
EXCEPTION WHEN unique_violation OR deadlock_detected THEN DECLARE d text; c text; BEGIN
  GET STACKED DIAGNOSTICS d = PG_EXCEPTION_DETAIL, c = PG_EXCEPTION_CONTEXT;  INSERT INTO failed VALUES (SQLSTATE, concat_ws(E'\n', me, SQLERRM, d, c)); END;
END $$;
ALTER PROCEDURE set_pair RENAME TO set_pair0;
CREATE PROCEDURE set_pair(p_one text, p_two text) LANGUAGE plpgsql AS $$ BEGIN
  TRUNCATE purchases, purchase_returns, production_orders, production_order_materials;
  CALL set_pair0(p_one, p_two);
  PERFORM sale('X' || n, mix(n, 0)) FROM generate_series(2, 601) n WHERE 'void' IN (p_one, p_two);
  PERFORM sale('U' || n, mix(n, 0)) FROM generate_series(2, 601) n WHERE 'unvoid' IN (p_one, p_two);
  PERFORM void_sale('U' || n, 'x', u()) FROM generate_series(2, 601) n WHERE 'unvoid' IN (p_one, p_two);
  PERFORM sale('Q' || n, mix(n, 0)) FROM generate_series(2, 601) n WHERE 'undo' IN (p_one, p_two);
  PERFORM ret('QR' || n, 'Q' || n, mix(n, 0)) FROM generate_series(2, 601) n WHERE 'undo' IN (p_one, p_two);
  IF 'make' IN (p_one, p_two) THEN   -- the two raw materials in either order; what is made is a new item each time
    INSERT INTO products (id, tenant_id, name, "costPrice", stock) SELECT 'F' || n, t(), 'F', 10, 0 FROM generate_series(2, 601) n;
    INSERT INTO production_orders (id, tenant_id, finished_product_id, qty_produced, status) SELECT oid_of(n), t(), 'F' || n, 1, 'PLANNED' FROM generate_series(2, 601) n;
    INSERT INTO production_order_materials (production_order_id, raw_product_id, qty_consumed) SELECT oid_of(n), e ->> 'id', 1 FROM generate_series(2, 601) n, jsonb_array_elements(mix(n, 0)) e;
  END IF;
  ALTER SEQUENCE turn RESTART 2;
END $$;
SQL
for a in void unvoid undo purchase preturn make; do for b in sale dispatch return edit load unload trip count; do PAIRS="$PAIRS $a:$b"; done; done
PAIRS="$PAIRS void:void void:unvoid void:undo void:purchase void:preturn void:make unvoid:unvoid unvoid:undo unvoid:purchase unvoid:preturn unvoid:make undo:undo undo:purchase undo:preturn undo:make purchase:purchase purchase:preturn purchase:make preturn:preturn preturn:make make:make"
DEFS="SELECT string_agg(pg_get_functiondef(oid) || proacl::text, E'\n' ORDER BY proname) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ($SIX, $FNS, 'process_sale', 'dispatch_sale', 'adjust_inventory_atomic', 'tg_product_batches_log_movement')"

# 2,500 operations, each committed on its own; refused ones are in it too
cat > "$DIR/six.sql" <<'SQL'
SET client_min_messages = warning;
SELECT wipe();  TRUNCATE purchases, purchase_returns, suppliers, production_orders, production_order_materials, production_costs;
SELECT setseed(0.272);
DROP TABLE IF EXISTS said, todo;
CREATE UNLOGGED TABLE said (n int, what text, answer text);
INSERT INTO suppliers (id, tenant_id, name) SELECT '00000000-0000-0000-0000-00000000005' || i, t(), 'S' || i FROM generate_series(1, 3) i;
-- 1 to 18 on the shelf, 19 to 24 on the van only, 25 to 28 nowhere, 29 and 30 services
INSERT INTO products (id, tenant_id, name, "costPrice", stock, product_type) SELECT 'P' || i, t(), 'P' || i, 10 + i, 0, CASE WHEN i > 28 THEN 'SERVICE' ELSE 'GOODS' END FROM generate_series(1, 30) i;
INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity) SELECT CASE WHEN i < 19 THEN w() ELSE van() END, 'P' || i, t(), 300 FROM generate_series(1, 24) i;
INSERT INTO product_batches (product_id, tenant_id, unit_cost, qty_received, qty_remaining, received_date, created_at, origin) SELECT 'P' || (1 + i % 20), t(), 5 + i, 40, 40, date '2026-10-01' + i, timestamptz '2026-10-01' + i * interval '1 minute', 'PURCHASE' FROM generate_series(1, 60) i;
CREATE UNLOGGED TABLE todo AS SELECT n, 1 + floor(random() * 16)::int AS k, 1 + floor(random() * n)::int AS b, round((random() * 9)::numeric, 3) AS q, random() AS r,
  (SELECT jsonb_agg(li(CASE WHEN random() < 0.02 THEN 'typed' ELSE 'P' || (1 + floor(random() * 30)) END, round((random() * 9)::numeric, 3) + 0.001)) FROM generate_series(1, 1 + (n * 7 % 4))) AS items
  FROM generate_series(1, 2500) n;
CREATE OR REPLACE FUNCTION do_one(n int, k int, b int, q numeric, r float8, items jsonb) RETURNS void LANGUAGE plpgsql AS $$
#variable_conflict use_variable
DECLARE a text; p text := items -> 0 ->> 'id'; v text; s text := '00000000-0000-0000-0000-00000000005' || (1 + n % 4); x text := 'ok'; BEGIN
  BEGIN
    IF n < 60 OR k <= 4 THEN a := 'sale';  PERFORM sale('N' || n, items, CASE WHEN k = 1 THEN 'DELIVERY' ELSE 'PICKUP' END, CASE WHEN k = 2 THEN van() WHEN k = 3 THEN shelf(1) END);
      IF r < 0.05 THEN DELETE FROM sale_items WHERE sale_id = 'N' || n; END IF;                            -- a bill with no line rows
      IF r > 0.97 THEN UPDATE sale_items SET product_id = NULL WHERE sale_id = 'N' || n AND line_no = 1; END IF;   -- a line whose item is gone
    ELSIF k = 5 THEN a := 'dispatch';  SELECT id INTO v FROM sales WHERE fulfillment_status = 'PENDING_DISPATCH' AND voided_at IS NULL ORDER BY id LIMIT 1;  PERFORM dispatch_sale(v, u());
    ELSIF k IN (6, 7) THEN a := 'return';  SELECT id INTO v FROM sales ORDER BY abs(substr(id, 2)::int - b), id LIMIT 1;
      PERFORM ret('RT' || n, v, (SELECT COALESCE(jsonb_agg(li(e ->> 'id', CASE WHEN r < 0.4 THEN (e ->> 'quantity')::numeric ELSE round((e ->> 'quantity')::numeric / 2, 3) END)), '[]') FROM sales z, jsonb_array_elements(z.items) e WHERE z.id = v));
    ELSIF k IN (8, 9) THEN a := 'void';  SELECT id INTO v FROM sales ORDER BY abs(substr(id, 2)::int - b), id LIMIT 1;  PERFORM void_sale(v, 'x', u());
    ELSIF k = 10 THEN a := 'unvoid';  SELECT id INTO v FROM sales WHERE voided_at IS NOT NULL OR r < 0.1 ORDER BY abs(substr(id, 2)::int - b), id LIMIT 1;  PERFORM unvoid_sale(v, NULL, u());
    ELSIF k = 11 THEN a := 'undo';  SELECT id INTO v FROM sales_returns ORDER BY abs(substr(id, 3)::int - b), id LIMIT 1;
      IF r < 0.3 THEN UPDATE sales_returns SET added_batches = NULL, restock_location_id = NULL WHERE id = v; END IF;     -- one recorded before those columns
      PERFORM reverse_sales_return(COALESCE(v, 'none'), t());
    ELSIF k IN (12, 13) THEN a := 'purchase';
      SELECT id INTO v FROM purchases ORDER BY abs(substr(id, 3)::int - b), id LIMIT 1;
      PERFORM process_purchase(CASE WHEN r BETWEEN 0.2 AND 0.25 THEN v ELSE 'PU' || n END, CASE WHEN r > 0.95 THEN NULL ELSE p END, CASE WHEN r < 0.1 THEN 0 WHEN r < 0.13 THEN -q ELSE q END, 118, s, CASE n % 3 WHEN 0 THEN 'CREDIT' ELSE 'CASH' END, '2026-12-05', 'x', u()::text,
        CASE WHEN n % 5 = 0 THEN van() WHEN n % 5 = 1 THEN w() END, t(), p_paid_amount => CASE WHEN n % 7 = 0 THEN 40 END,
        p_taxable_amount => CASE WHEN n % 2 = 0 THEN 100 END, p_tax_rate => CASE WHEN n % 2 = 0 THEN CASE WHEN n % 22 = 0 THEN 5 ELSE 18 END END, p_cgst_amount => CASE WHEN n % 2 = 0 THEN 9 END, p_sgst_amount => CASE WHEN n % 2 = 0 THEN 9 END, p_prices_include_gst => CASE WHEN n % 4 = 0 THEN true END);
    ELSIF k = 14 THEN a := 'preturn';  SELECT id, linked_product_id INTO v, p FROM purchases WHERE linked_product_id IS NOT NULL OR r > 0.9 ORDER BY abs(substr(id, 3)::int - b), id LIMIT 1;
      PERFORM process_purchase_return('PR' || n, t(), CASE WHEN r < 0.7 THEN v END, s::uuid, 'x', p, p, round(q / 3, 3), 5, round(q, 2), 'x', '2026-12-05', CASE WHEN n % 4 = 0 THEN shelf(2) WHEN n % 4 = 1 THEN w() END);
    ELSE a := 'make';
      INSERT INTO production_orders (id, tenant_id, finished_product_id, qty_produced, status) VALUES (oid_of(n), t(), CASE WHEN r < 0.2 THEN p ELSE 'P' || (1 + b % 30) END, CASE WHEN r > 0.95 THEN 0 ELSE q END, 'PLANNED');
      INSERT INTO production_order_materials (production_order_id, raw_product_id, qty_consumed) SELECT oid_of(n), e ->> 'id', CASE WHEN r > 0.8 AND e ->> 'id' = p THEN 900 ELSE (e ->> 'quantity')::numeric END FROM jsonb_array_elements(items) e;
      INSERT INTO production_costs VALUES (oid_of(n), round(q * 3, 2));
      x := complete_production_order(oid_of(n), t())::text;  IF n % 9 = 0 THEN x := x || complete_production_order(oid_of(n), t())::text; END IF;
    END IF;
  EXCEPTION WHEN OTHERS THEN x := SQLSTATE || ' ' || SQLERRM; END;
  INSERT INTO said VALUES (n, a, x);
END $$;
DO $$ DECLARE d record; BEGIN
  FOR d IN SELECT * FROM todo ORDER BY n LOOP PERFORM do_one(d.n, d.k, d.b, d.q, d.r, d.items);  COMMIT; END LOOP;
END $$;
SELECT 'said', n, what, answer FROM said ORDER BY n;
SELECT 'sale', id, fulfillment_status, "totalCogs", "paidAmount", "paymentStatus", status, voided_at IS NULL FROM sales ORDER BY id;
SELECT 'product', id, stock, "costPrice" FROM products ORDER BY id;
SELECT 'balance', location_id, product_id, tenant_id, quantity, deleted_at FROM inventory_balances ORDER BY 2, 3;
SELECT 'move', product_id, type, quantity, reason, warehouse_id FROM movement_log ORDER BY 2, 5, 3, 4, 6;
SELECT 'batch', product_id, unit_cost, qty_received, qty_remaining, origin, note, deleted_at IS NULL FROM product_batches ORDER BY 2, 3, 4, 5, 6, 7, 8;
SELECT 'taken', sale_id, product_id, qty_taken, unit_cost FROM sale_batch_consumption ORDER BY 2, 3, 4, 5;
SELECT 'returned', return_id, line_no, quantity, cost_price FROM sales_return_items ORDER BY 2, 3;
SELECT 'van', product_id, movement_type, qty_delta, qty_after FROM vehicle_stock_movements ORDER BY 2, 3, 4, 5;
SELECT 'purchase', id, linked_product_id, quantity, total_amount, paid_amount, taxable_amount, supplier_id FROM purchases ORDER BY 2;
SELECT 'purchase return', id, purchase_id, product_id, quantity, total_amount FROM purchase_returns ORDER BY 2;
SELECT 'supplier', id, balance FROM suppliers ORDER BY 2;
SELECT 'made', finished_product_id, qty_produced, status, material_cost, other_cost, unit_cost FROM production_orders ORDER BY id;
SELECT 'used', production_order_id, raw_product_id, qty_consumed, unit_cost_at_build, line_cost FROM production_order_materials ORDER BY 2, 3, 4;
SQL
six() { $PSQL -f "$DIR/six.sql" > "$DIR/six.$1" 2> "$DIR/err" && [ ! -s "$DIR/err" ] || die "4. $(head -5 "$DIR/err")"; }

# ---- 2 and 3. before; the migration
$PSQL -1 -f "$M" > "$DIR/err" 2>&1 && die "3. it ran without 20270265"
grep -q 'apply 20270265 first' "$DIR/err" || die "3. $(cat "$DIR/err")"
for f in 20270261_first_sales_at_once 20270262_first_stock_at_once 20270265_stock_rows_in_one_order; do $PSQL -1 -f "$MIG/$f.sql" 2> "$DIR/err" || die "2. $(cat "$DIR/err")"; done
$PSQL -c "$BODIES" | cmp -s - "$DIR/live" || die "2. 20270262 or 20270265 changed one of the six"
all_pairs > "$DIR/p0"
six before
for a in sale dispatch return void unvoid undo purchase preturn make; do
  [ "$(grep -cE "^said\|[0-9]+\|$a\|(ok|.*\"success\": true)" "$DIR/six.before")" -ge 25 ] || die "4. too few $a: $(grep -E "^said\|[0-9]+\|$a\|" "$DIR/six.before" | head -5)"
done
for a in 'preturn\|P0001 Cannot return' 'make\|.*Insufficient stock' 'undo\|P0001 This bill is voided' 'purchase\|P0001 PURCHASE_TAX_MISMATCH' 'purchase\|23505' 'make\|.*already completed'; do
  [ "$(grep -cE "^said\|[0-9]+\|$a" "$DIR/six.before")" -ge 3 ] || die "4. too few refused: $a"
done
$PSQL -c "$DEFS" > "$DIR/defs1"
# one body that is not production's: nothing changes at all
$PSQL -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('complete_production_order'::regproc), 'Order already completed', 'Order is completed'); END \$x\$"
$PSQL -c "$DEFS" > "$DIR/defs.other"
$PSQL -1 -f "$M" > "$DIR/err" 2>&1 && die "3. it changed a body it was not written for"
grep -q 'not the body this was written for' "$DIR/err" || die "3. $(cat "$DIR/err")"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs.other" || die "3. a refused run changed something"
$PSQL -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('complete_production_order'::regproc), 'Order is completed', 'Order already completed'); END \$x\$"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs1" || die "3. not put back"
$PSQL -1 -f "$M" 2> "$DIR/notes" || die "3. $(cat "$DIR/notes")"
[ "$(grep -c 'one order' "$DIR/notes")" = 6 ] || die "3. $(cat "$DIR/notes")"
$PSQL -c "$DEFS" > "$DIR/defs2"
$PSQL -1 -f "$M" 2> "$DIR/notes"
[ "$(grep -c 'already has it' "$DIR/notes")" = 6 ] || die "3. $(cat "$DIR/notes")"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs2" || die "3. a second run changed something"
echo "ok 3  six functions, one block each; wants 20270265 first and production's bodies; run twice; grants kept"

# ---- 4. nothing else changed
six after
cmp "$DIR/six.before" "$DIR/six.after" || die "4. $(diff "$DIR/six.before" "$DIR/six.after" | head)"
echo "ok 4  2,500 operations one after another: all $(wc -l < "$DIR/six.after" | tr -d ' ') rows and answers the same"

# ---- 2 and 5. the pairs with it: no deadlock, no unit lost
all_pairs > "$DIR/p1"
echo "      deadlocks in 300 pairs: 20270262 and 20270265 | with 20270272"
paste -d' ' "$DIR/p0" "$DIR/p1" | awk '{ printf "      %-18s %4d %4d\n", $1, $2, $4; a += $2; b += $4 } END { printf "      %-18s %4d %4d\n", "all", a, b }' | tee "$DIR/table"
[ "$(awk '$1 == "all" { print ($2 > 0 && $3 == 0) }' "$DIR/table")" = 1 ] || { cat "$DIR"/why.*; die "5. deadlocks left, or none before"; }
for p in void:void:1200 unvoid:unvoid:-1200 void:unvoid:0 undo:undo:-1200 purchase:purchase:3000 purchase:void:2100 preturn:preturn:-600 purchase:preturn:1200 make:make:-600 make:purchase:1200 undo:sale:-1200; do
  WANT=${p##*:};  p=${p%:*}
  [ "$(pair "${p%:*}" "${p#*:}")" = 0 ] || die "5. $p failed"
  $PSQL -c "$TOTAL" > "$DIR/t1"
  [ "$(paste -d'|' "$DIR/t0" "$DIR/t1" | awk -F'|' '{ print $4 - $1, $5 - $2 }')" = "$WANT $WANT" ] || die "5. $p: units are off, $WANT expected: $(cat "$DIR/t0" "$DIR/t1")"
done
echo "ok 5  no deadlock in $(wc -l < "$DIR/p1" | tr -d ' ') pairs of kinds; every unit is there once"

# ---- 6. undone
U="$HERE/stock_rows_in_one_order_2_undo.sql"
$PSQL -1 -f "$U" 2> "$DIR/err" || die "6. $(cat "$DIR/err")"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs1" || die "6. undo is not exact"
$PSQL -1 -f "$U" 2> "$DIR/err" || die "6. $(cat "$DIR/err")"
$PSQL -c "$BODIES" | cmp -s - "$DIR/live" || die "6. not production's bodies"
echo "ok 6  undone exactly, back to production's six bodies"
echo "ALL OK"
