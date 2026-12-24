#!/bin/sh
# 20270265 on a throwaway local Postgres 17, never on Supabase: moves, trip ends,
# edits and returns take the stock rows in the sale's order. The database, its
# functions (production's bodies) and the 3,000 made-up operations are those of
# first_stock_at_once_local.sh, cut out of it at its section marks.
#
#   1. two calls at once on the same two products, 300 times for each pair of kinds:
#      deadlocks on production's bodies, with 20270262 alone, and with this one
#   2. the migration: wants 20270262 first, run twice, grants kept
#   3. 3,000 operations and 400 trips one after another: the same rows and answers
#   4. two loads, unloads, trips and returns at once: every unit counted once
#   5. undone: the bodies as they were
#
#   supabase/tests/stock_rows_in_one_order_local.sh     (about 4 minutes)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54363).
SETUP="$(cd "$(dirname "$0")" && pwd)/first_stock_at_once_local.sh"
eval "$(awk '/^# ---- 1\./ { exit } /^set -eu/ { on = 1 } on' "$SETUP")"
eval "$(awk '/^\$PSQL -f "\$DIR\/run.sql"/ { exit } /^# ---- 3a\./ { on = 1 } on' "$SETUP")"

# the end of a trip: 20260426's body with production's shop check, then 20270218 and 20270221
$PSQL -c 'ALTER TABLE routes ADD "vehicleId" text, ADD "driverId" text, ADD final_odometer text, ADD actual_cash numeric, ADD reconciled_at text'
# the van log's own id default (the second plus 6 hex digits) can clash about once in a hundred of these runs; that is not what is tested here
$PSQL -c "ALTER TABLE vehicle_stock_movements ALTER id SET DEFAULT gen_random_uuid()::text"
awk '/FUNCTION public.reconcile_vehicle_route/ { on = 1 } on { print } on && /^\$\$;/ { exit }' "$MIG/20260426_dispatch_reconcile_rpcs.sql" > "$DIR/trip.sql"
python3 - "$DIR/trip.sql" <<'PY'
import sys
s = open(sys.argv[1]).read()
def one(a, b):
    global s
    assert s.count(a) == 1, a
    s = s.replace(a, b)
one("BEGIN\n  v_tenant_id := p_tenant_id;", "BEGIN\n  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN\n    RAISE EXCEPTION 'Access denied';\n  END IF;\n  v_tenant_id := p_tenant_id;")
one("  item              RECORD;", "  item             RECORD;")
one("  IF v_vehicle_loc_id IS NOT NULL AND v_warehouse_loc IS NOT NULL\n     AND jsonb", "  IF v_vehicle_loc_id IS NOT NULL\n     AND v_warehouse_loc IS NOT NULL\n     AND jsonb")
open(sys.argv[1], 'w').write(s)
PY
$PSQL -f "$DIR/trip.sql"
closed reconcile_vehicle_route | $PSQL
for f in 20270218_route_reconcile_once 20270221_route_reconcile_cancelled_and_item; do $PSQL -f "$MIG/$f.sql" 2> "$DIR/err" || die "0. $(cat "$DIR/err")"; done

$PSQL <<'SQL'
CREATE TABLE pair (one text, two text);
CREATE FUNCTION mix(n bigint, d int) RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$   -- the same two products, in either order
  SELECT CASE WHEN n % 2 = d THEN jsonb_build_array(li('P' || n / 2 % 60), li('P' || n / 2 % 60 + 1)) ELSE jsonb_build_array(li('P' || n / 2 % 60 + 1), li('P' || n / 2 % 60)) END $$;
CREATE FUNCTION trip(p_id text, p_items jsonb) RETURNS void LANGUAGE sql AS $$
  SELECT reconcile_vehicle_route(p_id, 1, (SELECT jsonb_agg(jsonb_build_object('productId', e ->> 'id', 'quantity', e -> 'quantity')) FROM jsonb_array_elements(p_items) e), 0, t()) $$;
CREATE FUNCTION pair_turn() RETURNS void LANGUAGE plpgsql AS $$
DECLARE n bigint := nextval('turn'); me text; BEGIN
  SELECT CASE WHEN n % 2 = 0 THEN one ELSE two END INTO me FROM pair;
  WHILE (SELECT last_value FROM turn) < n / 2 * 2 + 1 LOOP EXIT WHEN clock_timestamp() > now() + interval '2 seconds'; END LOOP;   -- both start together
  CASE me
    WHEN 'sale' THEN PERFORM sale('S' || n, mix(n, 0));
    WHEN 'dispatch' THEN PERFORM dispatch_sale('D' || n, u());
    WHEN 'return' THEN PERFORM ret('RT' || n, 'V' || n, mix(n, 0));
    WHEN 'edit' THEN PERFORM edit('E' || n, mix(n, 0));
    WHEN 'trip' THEN PERFORM trip('T' || n, mix(n, 0));
    WHEN 'load' THEN PERFORM transfer_inventory_atomic('P' || n / 2 % 60, w(), van(), 1, t(), 'x');
    WHEN 'unload' THEN PERFORM transfer_inventory_atomic('P' || n / 2 % 60, van(), w(), 1, t(), 'x');
    WHEN 'count' THEN PERFORM adjust_inventory_atomic('P' || n / 2 % 60, w(), 1, 'c', 'x', t(), p_consume_batches => true);
  END CASE;
EXCEPTION WHEN unique_violation OR deadlock_detected THEN DECLARE d text; c text; BEGIN
  GET STACKED DIAGNOSTICS d = PG_EXCEPTION_DETAIL, c = PG_EXCEPTION_CONTEXT;  INSERT INTO failed VALUES (SQLSTATE, concat_ws(E'\n', me, SQLERRM, d, c)); END;
END $$;
CREATE PROCEDURE set_pair(p_one text, p_two text) LANGUAGE plpgsql AS $$ BEGIN
  PERFORM wipe();  TRUNCATE failed, pair;  INSERT INTO pair VALUES (p_one, p_two);
  INSERT INTO products (id, tenant_id, name, "costPrice", stock) SELECT 'P' || i, t(), 'P' || i, 10, 0 FROM generate_series(0, 60) i;
  INSERT INTO product_batches (product_id, tenant_id, unit_cost, qty_received, qty_remaining, received_date, origin) SELECT 'P' || i, t(), 8, 9000, 9000, '2026-11-01', 'PURCHASE' FROM generate_series(0, 60) i;
  INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity) SELECT l, 'P' || i, t(), 9000 FROM generate_series(0, 60) i, unnest(ARRAY[w(), van()]) l;
  PERFORM sale('V' || n, mix(n, 1)) FROM generate_series(2, 601) n WHERE 'return' IN (p_one, p_two);
  PERFORM sale('E' || n, mix(n, 1)) FROM generate_series(2, 601) n WHERE 'edit' IN (p_one, p_two);
  PERFORM sale('D' || n, mix(n, 0), 'DELIVERY') FROM generate_series(2, 601) n WHERE 'dispatch' IN (p_one, p_two);
  INSERT INTO routes (id, tenant_id, status, "vehicleId") SELECT 'T' || n, t(), 'ACTIVE', 'V1' FROM generate_series(2, 601) n WHERE 'trip' IN (p_one, p_two);
  ALTER SEQUENCE turn RESTART 2;
END $$;
SQL
TOTAL="SELECT (SELECT sum(quantity) FROM inventory_balances), (SELECT sum(stock) FROM products), (SELECT sum(qty_remaining) FROM product_batches)"
pair() { # one two: deadlocks in 300 pairs
  $PSQL -c "CALL set_pair('$1', '$2')" -c "VACUUM ANALYZE"
  $PSQL -c "$TOTAL" > "$DIR/t0"
  echo "SELECT pair_turn();" > "$DIR/turn.sql"
  "$BIN/pgbench" -n -c 2 -j 2 -t 300 -f "$DIR/turn.sql" -h 127.0.0.1 -p "$PORT" -U postgres postgres > "$DIR/bench" 2>&1 || die "pair $1 $2: $(grep -m3 -i error "$DIR/bench")"
  $PSQL -c "SELECT count(*) FROM failed"
  $PSQL -c "SELECT * FROM failed" > "$DIR/why.$1.$2"
}
PAIRS="sale:sale sale:dispatch sale:return dispatch:return return:return sale:edit edit:edit edit:return load:unload load:load load:sale unload:sale unload:return unload:edit unload:dispatch trip:sale trip:dispatch trip:return trip:edit trip:load trip:unload trip:trip count:trip count:unload count:return count:edit"
all_pairs() { for p in $PAIRS; do echo "$p $(pair "${p%:*}" "${p#*:}")"; done; }

FNS="'transfer_inventory_atomic', 'reconcile_vehicle_route', 'edit_sale', 'process_sales_return'"
DEFS="SELECT string_agg(pg_get_functiondef(oid) || proacl::text, E'\n' ORDER BY proname) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ($FNS, 'process_sale', 'dispatch_sale', 'adjust_inventory_atomic', 'unvoid_sale', 'void_sale', 'tg_product_batches_log_movement')"

# 400 trips: load two or three items, sell off the van, bring some back; too much, a cancelled trip and a second end are refused
cat > "$DIR/trips.sql" <<'SQL'
SET client_min_messages = warning;
SELECT wipe();  SELECT setseed(0.265);
CREATE TEMP TABLE said (n int, what text, answer text);
INSERT INTO products (id, tenant_id, name, "costPrice", stock, product_type) SELECT 'P' || i, t(), 'P' || i, 10, 0, CASE WHEN i > 28 THEN 'SERVICE' ELSE 'GOODS' END FROM generate_series(1, 30) i;
INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity, deleted_at) SELECT CASE WHEN i < 21 THEN w() ELSE van() END, 'P' || i, t(), 900, CASE WHEN i IN (7, 23) THEN now() END FROM generate_series(1, 28) i;
CREATE TEMP TABLE todo AS SELECT n, random() r, (SELECT jsonb_agg(li('P' || (1 + floor(random() * 30)), round((random() * 9)::numeric, 3))) FROM generate_series(1, 1 + n % 4)) items FROM generate_series(1, 400) n;
DO $$ DECLARE x record; e jsonb; a text; BEGIN
  FOR x IN SELECT * FROM todo ORDER BY n LOOP
    INSERT INTO routes (id, tenant_id, status, "vehicleId") VALUES ('T' || x.n, t(), CASE WHEN x.n % 40 = 0 THEN 'CANCELLED' ELSE 'ACTIVE' END, 'V1');
    FOR e IN SELECT * FROM jsonb_array_elements(x.items) LOOP
      BEGIN a := 'load';  PERFORM transfer_inventory_atomic(e ->> 'id', w(), van(), (e ->> 'quantity')::numeric, t(), 'x');  INSERT INTO said VALUES (x.n, a, 'ok');
      EXCEPTION WHEN raise_exception OR check_violation THEN INSERT INTO said VALUES (x.n, a, SQLERRM); END;
    END LOOP;
    BEGIN a := 'trip';  PERFORM trip('T' || (x.n - (x.n % 25 = 0)::int), CASE WHEN x.r < 0.1 THEN x.items || '[{"id":"none","quantity":1}]' WHEN x.r < 0.2 THEN x.items || '[{"quantity":1}]' WHEN x.r < 0.3 THEN x.items || (x.items -> 0) ELSE x.items END);  INSERT INTO said VALUES (x.n, a, 'ok');
    EXCEPTION WHEN raise_exception OR check_violation OR foreign_key_violation THEN INSERT INTO said VALUES (x.n, a, SQLERRM); END;
  END LOOP;
END $$;
SELECT 'said', * FROM said ORDER BY n, what, answer;
SELECT 'route', id, status, actual_cash FROM routes ORDER BY 2;
SELECT 'product', id, stock, "costPrice" FROM products ORDER BY id;
SELECT 'balance', location_id, product_id, quantity, deleted_at IS NULL FROM inventory_balances ORDER BY 2, 3;
SELECT 'move', product_id, type, quantity, reason, warehouse_id FROM movement_log ORDER BY 2, 5, 3, 4, 6;
SELECT 'batch', product_id, unit_cost, qty_received, qty_remaining, origin FROM product_batches ORDER BY 2, 3, 4, 5, 6;
SQL
lists() { for l in run trips; do $PSQL -f "$DIR/$l.sql" > "$DIR/$l.$1" 2> "$DIR/err" || die "3. $l: $(cat "$DIR/err")"; [ -s "$DIR/err" ] && die "3. $(head -3 "$DIR/err")"; done; return 0; }

# ---- 1. production, then 20270262 alone
all_pairs > "$DIR/p0"
M="$MIG/20270265_stock_rows_in_one_order.sql"
$PSQL -1 -f "$M" > "$DIR/err" 2>&1 && die "2. it ran without 20270262"
grep -q 'apply 20270262 first' "$DIR/err" || die "2. $(cat "$DIR/err")"
for f in 20270261_first_sales_at_once 20270262_first_stock_at_once; do $PSQL -1 -f "$MIG/$f.sql" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"; done
all_pairs > "$DIR/p1"
lists before
for w in load trip; do for a in ok '.*[a-z]{4}'; do [ "$(grep -cE "^said\|[0-9]+\|$w\|$a" "$DIR/trips.before")" -gt 60 ] || die "3. too few: $w $a"; done; done

# ---- 2. the migration
$PSQL -c "$DEFS" > "$DIR/defs1"
$PSQL -1 -f "$M" 2> "$DIR/notes" || die "2. $(cat "$DIR/notes")"
[ "$(grep -c 'one order' "$DIR/notes")" = 4 ] || die "2. $(cat "$DIR/notes")"
$PSQL -c "$DEFS" > "$DIR/defs2"
$PSQL -1 -f "$M" 2>/dev/null
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs2" || die "2. a second run changed something"
echo "ok 2  four functions, the cost part's md5 and the grants the same; wants 20270262 first; run twice"

# ---- 3. nothing else changed
lists after
for l in run trips; do cmp "$DIR/$l.before" "$DIR/$l.after" || die "3. $l: $(diff "$DIR/$l.before" "$DIR/$l.after" | head)"; done
echo "ok 3  3,000 operations and 400 trips one after another: all $(cat "$DIR/run.after" "$DIR/trips.after" | wc -l | tr -d ' ') rows and answers the same"

# ---- 1 and 4. the pairs with it: no deadlock, and no unit lost
all_pairs > "$DIR/p2"
echo "      deadlocks in 300 pairs: production | 20270262 alone | with 20270265"
paste -d' ' "$DIR/p0" "$DIR/p1" "$DIR/p2" | awk '{ printf "      %-18s %4d %4d %4d\n", $1, $2, $4, $6; a += $2; b += $4; c += $6 } END { printf "      %-18s %4d %4d %4d\n", "all", a, b, c }' | tee "$DIR/table"
[ "$(awk '$1 == "all" { print ($2 > 0 && $4 == 0) }' "$DIR/table")" = 1 ] || { cat "$DIR"/why.*; die "4. deadlocks left, or none before"; }
for p in load:unload unload:sale trip:trip trip:load return:return; do
  [ "$(pair "${p%:*}" "${p#*:}")" = 0 ] || die "4. $p failed"
  $PSQL -c "$TOTAL" > "$DIR/t1"
  case $p in unload:sale) WANT=600;; return:return) WANT=-1200;; *) WANT=0;; esac
  [ "$(paste -d'|' "$DIR/t0" "$DIR/t1" | awk -F'|' '{ print $1 - $4, $2 - $5 }')" = "$WANT $WANT" ] || die "4. $p: units are off: $(cat "$DIR/t0" "$DIR/t1")"
done
echo "ok 4  no deadlock in $(wc -l < "$DIR/p2" | tr -d ' ') pairs of kinds; on the shelf and on the van every unit is there once"

# ---- 5. undone
$PSQL -1 -f "$HERE/stock_rows_in_one_order_undo.sql" 2>/dev/null
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs1" || die "5. undo is not exact"
echo "ok 5  undone exactly, back to 20270262"
echo "ALL OK"
