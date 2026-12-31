#!/bin/sh
# 20270277 on a throwaway local Postgres 17, never on Supabase. The database, the kinds of calls and
# the 4,000 made-up operations are those of same_document_waits_local.sh, cut out of it.
#
#   1. the migration: wants 20270274 first and its bodies, run twice, grants kept, the new function
#      closed to every login
#   2. two calls at once, 300 times each kind, before and after: deadlocks; items whose stock total
#      is not the sum of their shelves; customers whose balance is not what their bills say
#   3. 4,000 operations one after another: the same rows and the same answers
#   4. the 180 pairs of kinds of 20270272 and 20270274: no deadlock
#   5. undone exactly, and 20270274 cannot be undone before it
#
#   supabase/tests/sums_after_the_wait_local.sh     (about 8 minutes)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54363).
eval "$(awk '/^# ---- 2\. with 20270272 alone/ { exit } { print }' "$(dirname "$0")/same_document_waits_local.sh")"
Q="$MIG/20270277_sums_after_the_wait.sql"
FIVE="'_recalc_outstanding_for_client', 'sync_product_stock_sum', 'recost_purchase_batches', 'edit_purchase', 'edit_purchase_bill', '_hold_bills_of_purchases'"
DEFS=$(echo "$DEFS" | sed "s/proname IN (/proname IN ($FIVE, /")
for f in _recalc_outstanding_for_client recost_purchase_batches edit_purchase edit_purchase_bill; do closed $f | $PSQL; done
for f in 20270261_first_sales_at_once 20270262_first_stock_at_once 20270265_stock_rows_in_one_order 20270272_stock_rows_in_one_order_2; do $PSQL -1 -f "$MIG/$f.sql" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"; done
$PSQL -1 -f "$Q" > "$DIR/err" 2>&1 && die "1. it ran without 20270274"
grep -q 'apply 20270274 first' "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -1 -f "$N" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -c "$DEFS" > "$DIR/defs0"

$PSQL <<'SQL'
DO $x$ BEGIN EXECUTE replace(pg_get_functiondef('act'::regproc), '  END CASE;', $n$
    -- bill S sold 2 of each item of purchase bill B; up to 3 ms later than the other call, whose first part is slower
    WHEN 'void S' THEN PERFORM pg_sleep(0.003 * random());  PERFORM void_sale('S' || e, 'x', u());
    WHEN 'edit S' THEN PERFORM pg_sleep(0.003 * random());  PERFORM edit('S' || e, (SELECT jsonb_agg(z || '{"quantity": 1}') FROM jsonb_array_elements(mix(e, 0)) z));
    WHEN 'cost B' THEN PERFORM edit_purchase_bill(t(), 'B' || e, NULL, 'CASH', '2026-12-05', 'x', (SELECT jsonb_agg(jsonb_build_object('id', 'B' || e || '-' || o, 'product_id', z ->> 'id', 'quantity', 5, 'total_amount', 5 * (12 + n % 5), 'unit_cost', 12 + n % 5)) FROM jsonb_array_elements(mix(e, 0)) WITH ORDINALITY x(z, o)), 'x', NULL);
    WHEN 'cost B2' THEN PERFORM edit_purchase('B' || e || '-2', t(), mix(e, 0) -> 1 ->> 'id', NULL, 5, 90, 18, 'CASH', '2026-12-05', 'x', 'x');
    WHEN 'recost B' THEN PERFORM recost_purchase_batches('B' || e || '-' || o, 10 + n % 5, t()) FROM generate_series(1, 2) o;
    WHEN 'return K2' THEN PERFORM process_sales_return('KS' || n, t(), 'K2-' || e, NULL, 'C' || e, 'C', mix(e, 0), 1, 'r', '2026-12-07');
  END CASE;$n$); END $x$;
CREATE PROCEDURE sell_from_b() LANGUAGE plpgsql AS $$ BEGIN
  PERFORM sale('S' || n, mix(n, 0)) FROM generate_series(2, 601) n;
  UPDATE sale_batch_consumption c SET batch_id = b.id FROM product_batches b
   WHERE c.sale_id LIKE 'S%' AND b.product_id = c.product_id AND b.purchase_id LIKE 'B' || substr(c.sale_id, 2) || '-%';
END $$;
SQL
WRONG="SELECT (SELECT count(*) FROM products p WHERE p.stock IS DISTINCT FROM COALESCE((SELECT sum(quantity) FROM inventory_balances b WHERE b.product_id = p.id), 0) AND EXISTS (SELECT 1 FROM inventory_balances b WHERE b.product_id = p.id))
  || '|' || (SELECT count(*) FROM clients WHERE outstanding_balance IS DISTINCT FROM _client_balance(tenant_id, id))"
at_once2() { # as at_once, with the bills S where there are purchase bills B
  $PSQL -c "CALL set_pair('${3%:*}', '${3#*:}')" -c "TRUNCATE answers, clients, client_payments" > /dev/null
  [ "$3" != buy:buy ] || $PSQL -c "SELECT count(buy('B' || n, mix(n, 0))::text) FROM generate_series(2, 601) n" -c "CALL sell_from_b()" > /dev/null
  $PSQL -c "UPDATE pair SET one = '$1', two = '$2'"
  [ "$3" != sale:sale ] || $PSQL -c "CALL set_clients()"
  $PSQL -c "VACUUM ANALYZE" -c "ALTER SEQUENCE turn RESTART 2"
  [ "$($PSQL -c "$WRONG")" = "0|0" ] || die "2. $1 with $2: not right to begin with: $($PSQL -c "$WRONG")"
  echo "SELECT same_turn();" > "$DIR/turn.sql"
  "$BIN/pgbench" -n -c 2 -j 2 -t 300 -f "$DIR/turn.sql" -h 127.0.0.1 -p "$PORT" -U postgres postgres > "$DIR/bench" 2>&1 || die "$1 with $2: $(grep -m3 -i error "$DIR/bench")"
}
pairs() { while IFS='|' read -r A B D; do
    case $A$B in *K*) $PSQL -c "CALL clients_on(true)";; esac
    at_once2 "$A" "$B" "$D"
    echo "$A + $B|$($PSQL -c "SELECT count(*) FROM failed")|$($PSQL -c "$WRONG")"
    $PSQL -c "CALL clients_on(false)"
    $PSQL -c "SELECT what, left(answer, 70), count(*) FROM answers GROUP BY 1, 2 ORDER BY 1, 2" > "$DIR/pans.$1.$(echo "$A.$B" | tr ' ' _)"
  done <<'LIST'
cost B|void S|buy:buy
cost B2|void S|buy:buy
recost B|void S|buy:buy
cost B|edit S|buy:buy
recost B|edit S|buy:buy
cost B|recost B|buy:buy
cost B|cost B|buy:buy
cost B|preturn B|buy:buy
cost B|writeoff B|buy:buy
recost B|recost B|buy:buy
damage|void X|void:void
damage|dispatch D|dispatch:dispatch
damage|return V|return:return
damage|undo Q|undo:undo
damage|sale N|sale:sale0
damage|damage|sale:sale0
return K2|void K1|sale:sale
return K2|undo K3|sale:sale
return K2|unvoid K4|sale:sale
return K2|sale K|sale:sale
return K2|pay K|sale:sale
pay K|unvoid K4|sale:sale
pay K|undo K3|sale:sale
return K2|return K2|sale:sale
void K1|void K2|sale:sale
LIST
}

# ---- before
pairs before > "$DIR/w0"
for p in 'cost B + void S' 'cost B + edit S'; do [ "$(grep "^$p|" "$DIR/w0" | cut -d'|' -f2)" -gt 0 ] || die "2. the fault did not show: $p"; done
for p in 'damage + void X' 'return K2 + void K1'; do grep "^$p|" "$DIR/w0" | grep -qvE '\|0\|0$' || die "2. the fault did not show: $p: $(cat "$DIR/w0")"; done
six before
buys before

# ---- 1. the migration
$PSQL -1 -f "$Q" 2> "$DIR/notes" || die "1. $(cat "$DIR/notes")"
[ "$(grep -c ': changed' "$DIR/notes")" = 5 ] || die "1. $(cat "$DIR/notes")"
$PSQL -c "$DEFS" > "$DIR/defs2"
$PSQL -1 -f "$Q" 2> "$DIR/notes" || die "1. $(cat "$DIR/notes")"
[ "$(grep -c 'already has it' "$DIR/notes")" = 5 ] || die "1. $(cat "$DIR/notes")"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs2" || die "1. a second run changed something"
[ "$($PSQL -c "SELECT bool_or(has_function_privilege(r, '_hold_bills_of_purchases(uuid, text[])', 'EXECUTE')) FROM unnest('{anon,authenticated}'::text[]) r")" = f ] || die "1. a login can call the new function"
echo "ok 1  five functions, one place each, and one new one no login can call; wants 20270274 first; run twice"

# ---- 2. after
pairs after > "$DIR/w1"
echo "      300 at once: deadlocks, stock totals wrong, balances wrong | the same after"
paste -d'|' "$DIR/w0" "$DIR/w1" | awk -F'|' '{ printf "      %-24s %4d %4d %4d | %4d %4d %4d\n", $1, $2, $3, $4, $6, $7, $8 }'
[ -z "$(awk -F'|' '$3 != 0 || $4 != 0' "$DIR/w1")" ] || die "2. a total is wrong"
[ -z "$(awk -F'|' '$1 !~ /K/ && $2 != 0' "$DIR/w1")" ] || die "2. locked each other out: $(cat "$DIR"/why.* 2>/dev/null | head -20) $($PSQL -c "SELECT * FROM failed LIMIT 1")"
[ -z "$(paste -d'|' "$DIR/w0" "$DIR/w1" | awk -F'|' '$2 < 30 && $6 > $2 + 30')" ] || die "2. more deadlocks than before"
echo "ok 2  every total right; no deadlock left on the purchase side (those of one customer's payments wait for 20270233 and 20270237)"

# ---- 3. nothing else changed
six after
cmp "$DIR/six.before" "$DIR/six.after" || die "3. $(diff "$DIR/six.before" "$DIR/six.after" | head)"
buys after
cmp "$DIR/buys.before" "$DIR/buys.after" || die "3. $(diff "$DIR/buys.before" "$DIR/buys.after" | head)"
echo "ok 3  4,000 operations one after another: all $(cat "$DIR/six.after" "$DIR/buys.after" | wc -l | tr -d ' ') rows and answers the same"

# ---- 4. every pair of kinds
PAIRS="$OLDPAIRS $BUYPAIRS";  all_pairs > "$DIR/p1"
[ "$(awk '{ a += $2 } END { print a }' "$DIR/p1")" = 0 ] || { cat "$DIR"/why.*; die "4. $(awk '$2 > 0' "$DIR/p1")"; }
echo "ok 4  no deadlock in $(wc -l < "$DIR/p1" | tr -d ' ') pairs of kinds"

# ---- 5. undone
$PSQL -1 -f "$HERE/same_document_waits_undo.sql" > "$DIR/err" 2>&1 && die "5. 20270274 was undone first"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs2" || die "5. a refused undo changed something"
for i in 1 2; do $PSQL -1 -f "$HERE/sums_after_the_wait_undo.sql" 2> "$DIR/err" || die "5. $(cat "$DIR/err")"
  $PSQL -c "$DEFS" | cmp -s - "$DIR/defs0" || die "5. undo is not exact"; done
$PSQL -1 -f "$HERE/same_document_waits_undo.sql" 2> "$DIR/err" || die "5. $(cat "$DIR/err")"
echo "ok 5  undone exactly, run twice; then 20270274, which refuses any earlier"
echo "ALL OK"
