#!/bin/sh
# 20270276 on a throwaway local Postgres 17, never on Supabase: a stock move sent again after
# a lost answer is made once. The database and the 400 trips are those of
# stock_rows_in_one_order_local.sh, cut out of it at its section marks.
#
#   1. the migration: wants 20270265's body, one version left, owner and grants as before,
#      run twice
#   2. the same id again, two ids, a refused move, no id, an empty id, another function's id
#   3. 300 moves, each sent four times at once: made once
#   4. 400 trips without ids: the same rows and answers
#   5. undone: the function as it was
#
#   supabase/tests/transfer_resend_guard_local.sh     (about 1 minute)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54363).
eval "$(awk '/^# ---- 1\. production/ { exit } /^SETUP=/ { on = 1 } on' "$(dirname "$0")/stock_rows_in_one_order_local.sh")"
F="$MIG/20270276_transfer_resend_guard.sql"
FN="SELECT p.oid::regprocedure::text, md5(pg_get_functiondef(p.oid)), proowner::regrole, (SELECT array_agg(a::text ORDER BY a::text) FROM unnest(proacl) a) FROM pg_proc p WHERE proname = 'transfer_inventory_atomic'"
is() { [ "$2" = "$3" ] || die "$1: $2, not $3"; }

$PSQL -f "$HERE/transfer_resend_guard_body.sql"
is "0. production's body" "$($PSQL -c "SELECT md5(prosrc) FROM pg_proc WHERE proname = 'transfer_inventory_atomic'")" 39897d1cdc507815f43136f5fac87f1a

# ---- 1. the migration
for f in 20270261_first_sales_at_once 20270262_first_stock_at_once; do $PSQL -1 -f "$MIG/$f.sql" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"; done
$PSQL -1 -f "$F" > "$DIR/err" 2>&1 && die "1. it ran without 20270265"
grep -q 'not the body 20270265 leaves' "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -1 -f "$MIG/20270265_stock_rows_in_one_order.sql" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -f "$DIR/trips.sql" > "$DIR/trips.before"
$PSQL -c "$FN" > "$DIR/fn0"
$PSQL -1 -f "$F" 2> "$DIR/notes" || die "1. $(cat "$DIR/notes")"
$PSQL -c "$FN" > "$DIR/fn1"
is "1. versions" "$(wc -l < "$DIR/fn1" | tr -d ' ')" 1
is "1. arguments" "$(cut -d'|' -f1 "$DIR/fn1")" "transfer_inventory_atomic(text,uuid,uuid,numeric,uuid,text,text,text)"
is "1. owner and grants" "$(cut -d'|' -f3- "$DIR/fn1")" "$(cut -d'|' -f3- "$DIR/fn0")"
is "1. who may call it" "$($PSQL -c "SELECT string_agg(r || ' ' || has_function_privilege(r, 'transfer_inventory_atomic(text,uuid,uuid,numeric,uuid,text,text,text)', 'EXECUTE'), ' ') FROM unnest(ARRAY['anon', 'authenticated', 'service_role']) r")" "anon false authenticated true service_role true"
$PSQL -1 -f "$F" 2> "$DIR/notes" || die "1. $(cat "$DIR/notes")"
grep -q 'already has it' "$DIR/notes" || die "1. $(cat "$DIR/notes")"
$PSQL -c "$FN" | cmp -s - "$DIR/fn1" || die "1. a second run changed something"
echo "ok 1  wants 20270265's body; one version, owner and grants as before; run twice"

# ---- 2. one call after another
$PSQL > /dev/null <<'SQL'
SELECT wipe();
INSERT INTO products (id, tenant_id, name, "costPrice", stock) SELECT 'P' || i, t(), 'P' || i, 10, 0 FROM generate_series(1, 3) i;
INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity) SELECT w(), 'P' || i, t(), 100 FROM generate_series(1, 3) i;
SQL
move() { $PSQL -c "SELECT transfer_inventory_atomic('P1', w(), van(), $1, t(), 'x', 'n'${2:-})" 2>&1 | sed 's/^ERROR: *//' | head -1; }
at() { $PSQL -c "SELECT string_agg(quantity::float8::text, ' ' ORDER BY location_id = van()) FROM inventory_balances WHERE product_id = 'P1'"; }
logs() { $PSQL -c "SELECT count(*) FROM movement_log WHERE product_id = 'P1'"; }
is "2. first" "$(move 10 ", 'a'")/$(at)" "t/90 10"
is "2. the same id" "$(move 10 ", 'a'")/$(at)/$(logs)" "f/90 10/2"
is "2. another id" "$(move 10 ", 'b'")/$(at)" "t/80 20"
is "2. refused" "$(move 500 ", 'c'" | cut -d: -f1)/$(at)" "TRANSFER_SHORT/80 20"
is "2. the refused id again" "$(move 5 ", 'c'")/$(at)" "t/75 25"
is "2. no id, twice" "$(move 5)$(move 5)/$(at)" "tt/65 35"
is "2. an empty id, twice" "$(move 5 ", ''")$(move 5 ", ''")/$(at)" "tt/55 45"
$PSQL -c "SELECT adjust_inventory_atomic('P1', w(), 1, 'c', 'x', t(), p_op_id => 'd')" > /dev/null
is "2. an id adjust_inventory_atomic used" "$(move 1 ", 'd'")/$(at)" "t/55 46"
is "2. ids kept" "$($PSQL -c "SELECT string_agg(op_id, ' ' ORDER BY op_id) FROM processed_ops WHERE fn = 'transfer_inventory_atomic' AND tenant_id = t()" | sed "s/[0-9a-f-]*://g")" "a b c d"
is "2. by name, as the apps call it" "$($PSQL -c "SELECT transfer_inventory_atomic(p_product_id => 'P1', p_from_location_id => van(), p_to_location_id => w(), p_qty => 46, p_tenant_id => t(), p_user_id => 'x', p_note => NULL)")/$(at)" "t/101 0"
echo "ok 2  the same id moves once and answers false after; a refused id stays free; without an id as before"

# ---- 3. four at once
$PSQL -c "ALTER SEQUENCE turn RESTART 4" -c "UPDATE inventory_balances SET quantity = 1000" -c "CREATE TABLE said4 (e bigint, a boolean)"
cat > "$DIR/four.sql" <<'SQL'
WITH n AS MATERIALIZED (SELECT nextval('turn') / 4 AS e) INSERT INTO said4 SELECT e, transfer_inventory_atomic('P1', w(), van(), 1, t(), 'x', 'n', 'z' || e) FROM n;
SQL
"$BIN/pgbench" -n -c 4 -j 4 -t 300 -f "$DIR/four.sql" -h 127.0.0.1 -p "$PORT" -U postgres postgres > "$DIR/bench" 2>&1 || die "3. $(grep -m3 -i error "$DIR/bench")"
is "3. moved" "$(at)" "700 1300"
is "3. answers" "$($PSQL -c "SELECT count(*), count(*) FILTER (WHERE a), count(DISTINCT e) FILTER (WHERE a) FROM said4")" "1200|300|300"
echo "ok 3  300 moves, each sent four times at once: each made once"

# ---- 4. nothing else changed
$PSQL -f "$DIR/trips.sql" > "$DIR/trips.after"
cmp "$DIR/trips.before" "$DIR/trips.after" || die "4. $(diff "$DIR/trips.before" "$DIR/trips.after" | head)"
echo "ok 4  400 trips without ids: all $(wc -l < "$DIR/trips.after" | tr -d ' ') rows and answers the same"

# ---- 5. undone
U="$HERE/transfer_resend_guard_undo.sql"
for i in 1 2; do $PSQL -1 -f "$U" 2> "$DIR/err" || die "5. $(cat "$DIR/err")"; done
$PSQL -c "$FN" | cmp -s - "$DIR/fn0" || die "5. undo is not exact"
echo "ok 5  undone exactly; run twice"
echo "ALL OK"
