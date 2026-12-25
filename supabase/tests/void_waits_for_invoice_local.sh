#!/bin/sh
# 20270283 (HELD, see its header) on a throwaway local Postgres 17, never on Supabase. The database and the way
# two calls start together are those of one_invoice_per_bill_local.sh, cut out of it.
#
#   1. wants 20270282 first, runs twice, keeps grants, refuses another body, goes in before or after 20270232;
#      20270282 cannot be undone under it
#   2. one call: a void, a till void and a delete of a bill with a GST invoice, with only its automatic one,
#      with a cancelled and with a deleted GST invoice
#   3. void, till void and delete beside "make the GST invoice" of the same bill, 300 bills each, before and after
#   4. undone exactly
#
#   supabase/tests/void_waits_for_invoice_local.sh     (about 2 minutes)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54363), WITH_232 and UNDO_232 (20270232 and its undo).
eval "$(awk '/^# 1,500 operations, each committed/ { exit } { print }' "$(dirname "$0")/one_invoice_per_bill_local.sh")"
V="$MIG/20270283_void_waits_for_invoice.sql";  U="$HERE/void_waits_for_invoice_undo.sql"
P="$MIG/20270282_no_invoice_for_dead_bill.sql";  PU="$HERE/no_invoice_for_dead_bill_undo.sql"
{ awk '/CREATE TABLE public.till_bill_exceptions/ { on = 1 } on { sub(/ REFERENCES public.tenants\(id\) ON DELETE CASCADE/, ""); print } on && /^\);/ { exit }' "$MIG/20270184_till_sales.sql"
  for f in _till_flag _till_retryable _till_code till_void_sale; do def $f 20270184_till_sales.sql; done
  awk '/FUNCTION public.tg_sales_invoice_follows_bill\(\)/ { on = 1 } on { print } on && /^\$[a-z]*\$;/ { exit }' "$MIG/20270179_unvoid_restores_invoice_status_edit_sale_discount.sql"; } > "$DIR/till.sql"
$PSQL -f "$DIR/till.sql" 2> "$DIR/err" || die "0. $(cat "$DIR/err")"
$PSQL <<'SQL'
ALTER TABLE invoices ADD COLUMN IF NOT EXISTS status_before_cancel text;
CREATE TRIGGER trg_sales_invoice_follows_bill AFTER UPDATE ON sales FOR EACH ROW
  WHEN (OLD."paidAmount" IS DISTINCT FROM NEW."paidAmount" OR OLD."paymentStatus" IS DISTINCT FROM NEW."paymentStatus" OR (OLD.voided_at IS NULL) <> (NEW.voided_at IS NULL))
  EXECUTE FUNCTION tg_sales_invoice_follows_bill();
DO $x$ BEGIN
  EXECUTE replace(pg_get_functiondef('same_turn'::regproc), 'WHEN raise_exception OR', 'WHEN raise_exception OR invalid_parameter_value OR');
  EXECUTE replace(pg_get_functiondef('act'::regproc), '  END CASE;', $n$
    WHEN 'till void X' THEN DECLARE j jsonb := till_void_sale('X' || e, 'x'); BEGIN IF NOT (j ->> 'ok')::boolean THEN RETURN j ->> 'message'; END IF; END;
    WHEN 'till void K1' THEN DECLARE j jsonb := till_void_sale('K1-' || e, 'x'); BEGIN IF NOT (j ->> 'ok')::boolean THEN RETURN j ->> 'message'; END IF; END;
  END CASE;$n$);
END $x$;
SQL
DEFS=$(echo "$DEFS" | sed "s/proname IN (/proname IN ('void_sale', 'delete_sale', 'till_void_sale', /")
for f in 20270261_first_sales_at_once 20270262_first_stock_at_once 20270265_stock_rows_in_one_order 20270272_stock_rows_in_one_order_2 20270274_same_document_waits; do $PSQL -1 -f "$MIG/$f.sql" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"; done
$PSQL -1 -f "$O" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -1 -f "$V" > "$DIR/err" 2>&1 && die "1. it ran without 20270282"
grep -q 'apply 20270282 first' "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -1 -f "$P" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -c "$DEFS" > "$DIR/defs0"

# ---- 3. at once. What each line counts is in the heading printed below
RACES='invoice X|void X|void:void
invoice X to C|void X|void:void
invoice X|till void X|void:void
invoice X|delete X|void:void
invoice K1|void K1|sale:sale
invoice K1|till void K1|sale:sale
invoice K1|delete K1|sale:sale'
races() { echo "$RACES" | while IFS='|' read -r A B D; do
    case $D in sale:sale) K=true; ID="'K1-' || e";; *) K=false; ID="'X' || e";; esac
    $PSQL -c "CALL clients_on($K)" -c "TRUNCATE answers, clients, client_payments, invoices, invoice_counters, processed_ops, failed" -c "CALL set_pair('${D%:*}', '${D#*:}')"
    if [ $K = true ]; then $PSQL -c "CALL set_clients()"; else $PSQL -c "INSERT INTO clients (id, tenant_id, name) SELECT 'C' || n, t(), 'C' FROM generate_series(2, 602) n"; fi > /dev/null
    # every bill has its automatic invoice, as in the app
    $PSQL -c "INSERT INTO invoices (id, tenant_id, sale_id, invoice_number, status) SELECT 'INV-' || id, t(), id, 'INV-' || id, 'SENT' FROM sales ON CONFLICT DO NOTHING"
    $PSQL -c "UPDATE pair SET one = '$A', two = '$B'" -c "TRUNCATE failed" -c "VACUUM ANALYZE" -c "ALTER SEQUENCE turn RESTART 2"
    echo "SELECT same_turn();" > "$DIR/turn.sql"
    "$BIN/pgbench" -n -c 2 -j 2 -t 300 -f "$DIR/turn.sql" -h 127.0.0.1 -p "$PORT" -U postgres postgres > "$DIR/bench" 2>&1 || die "$A with $B: $(grep -m3 -i error "$DIR/bench")"
    $PSQL -c "WITH a AS (SELECT e, max(answer) FILTER (WHERE what LIKE 'invoice%') AS inv, max(answer) FILTER (WHERE what NOT LIKE 'invoice%') AS other FROM answers GROUP BY e),
        b AS (SELECT a.*, s.voided_at IS NOT NULL OR s.deleted_at IS NOT NULL AS dead,
                (SELECT count(*) FROM invoices i WHERE i.sale_id = s.id AND i.id <> 'INV-' || s.id AND i.deleted_at IS NULL) AS gst,
                (SELECT status = 'CANCELLED' OR deleted_at IS NOT NULL FROM invoices i WHERE i.id = 'INV-' || s.id) AS auto_gone
              FROM a JOIN sales s ON s.id = $ID)
      SELECT '$A + $B', count(*),
        count(*) FILTER (WHERE inv LIKE 'INV/%' AND gst = 1 AND NOT dead AND NOT auto_gone AND other LIKE 'This bill has GST invoice INV/%'),
        count(*) FILTER (WHERE inv ~ '^This bill was (voided|deleted), so a GST invoice cannot' AND gst = 0 AND dead AND auto_gone AND other = 'ok'),
        count(*) FILTER (WHERE dead AND gst > 0),
        (SELECT COALESCE(max(last_number), 0) FROM invoice_counters), (SELECT count(*) FROM failed) FROM b"
    $PSQL -c "SELECT what, regexp_replace(answer, '[0-9]+', '#', 'g'), count(*) FROM answers GROUP BY 1, 2 ORDER BY 1, 2" > "$DIR/said.$(echo "$A.$B" | tr ' ' _)"
  done; }
races > "$DIR/r0"

# ---- 1. the migration
sw() { $PSQL -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('$1'::regproc), '$2', '$3'); END \$x\$"; }
sw void_sale 'Void sale: ' 'Voided sale: '
$PSQL -1 -f "$V" > "$DIR/err" 2>&1 && die "1. it changed a body it was not written for"
grep -q 'void_sale is not the body this was written for' "$DIR/err" || die "1. $(cat "$DIR/err")"
sw void_sale 'Voided sale: ' 'Void sale: '
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs0" || die "1. a refused run changed something"
$PSQL -1 -f "$V" 2> "$DIR/err" || die "1. $(cat "$DIR/err")";  $PSQL -c "$DEFS" > "$DIR/defs1"
$PSQL -1 -f "$V" 2> "$DIR/err" || die "1. $(cat "$DIR/err")";  [ "$(grep -c 'already has it' "$DIR/err")" = 1 ] || die "1. $(cat "$DIR/err")"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs1" || die "1. the second run changed something"
$PSQL -1 -f "$PU" > "$DIR/err" 2>&1 && die "1. 20270282 was undone under it"
grep -q '20270283 is still in' "$DIR/err" || die "1. $(cat "$DIR/err")"
if [ -n "${WITH_232:-}" ]; then   # 20270232 and its undo, from their own branch
  $PSQL -1 -f "$WITH_232" 2> "$DIR/err" || die "1. 20270232 after it: $(cat "$DIR/err")";  $PSQL -c "$DEFS" > "$DIR/a"
  $PSQL -1 -f "$U" -f "$V" 2> "$DIR/err" || die "1. after 20270232: $(cat "$DIR/err")"
  $PSQL -c "$DEFS" | cmp -s - "$DIR/a" || die "1. before and after 20270232 are not the same"
  echo "ok 1a the same before and after 20270232"
fi
echo "ok 1  wants 20270282 first, one place, run twice, another body refused, 20270282 cannot be undone under it"

# ---- 2. one call
$PSQL -c "CALL clients_on(false)" -c "TRUNCATE answers, clients, invoices, invoice_counters, failed, till_bill_exceptions" -c "CALL set_pair('void', 'void')" > /dev/null
$PSQL -c "INSERT INTO invoices (id, tenant_id, sale_id, invoice_number, status) SELECT 'INV-' || id, t(), id, 'INV-' || id, 'SENT' FROM sales ON CONFLICT DO NOTHING"
q() { $PSQL -v VERBOSITY=verbose -c "$1" 2>&1 || true; }
make() { q "SELECT convert_sale_to_invoice('$1', u(), NULL, 'Name', '32ABCDE1234F1Z5') ->> 'invoice_number'"; }
no() { case "$1" in *"$2: $3"*"HINT:  $4"*) ;; *) die "2. wanted $3, got $1";; esac; }
state() { $PSQL -c "SELECT (s.voided_at IS NOT NULL) || ' ' || (s.deleted_at IS NOT NULL) || ' ' || i.status || ' ' || (i.deleted_at IS NOT NULL) FROM sales s JOIN invoices i ON i.id = 'INV-' || s.id WHERE s.id = '$1'"; }
q "SELECT void_sale('X2', 'x', u()), delete_sale('X4', t(), u()), void_sale('X6', 'x', u())" > /dev/null
[ "$(state X2)" = "true false CANCELLED false" ] || die "2. a bill with only its automatic invoice: $(state X2)"
no "$(make X2)" 22023 'This bill was voided, so a GST invoice cannot be made for it.' BILL_IS_VOIDED
no "$(make X4)" 22023 'This bill was deleted, so a GST invoice cannot be made for it.' BILL_IS_DELETED
[ "$($PSQL -c "SELECT (SELECT count(*) FROM invoices WHERE id <> 'INV-' || sale_id) || '|' || (SELECT count(*) FROM invoice_counters)")" = "0|0" ] || die "2. a refusal wrote something"
q "SELECT unvoid_sale('X6', NULL, u())" > /dev/null
N=$(make X6);  case "$N" in INV/*/0001) ;; *) die "2. put back: $N";; esac
[ "$(make X6)" = "$N" ] || die "2. asked again: $(make X6)"
B=$($PSQL -c "SELECT (SELECT sum(quantity) FROM inventory_balances), (SELECT count(*) FROM movement_log), (SELECT count(*) FROM sale_batch_consumption)")
no "$(q "SELECT void_sale('X6', 'x', u())")" P0001 "This bill has GST invoice $N. Cancel the invoice first, then the bill can be voided." BILL_IS_GST_INVOICE
[ "$(q "SELECT j ->> 'ok', j ->> 'refused', j ->> 'message' FROM till_void_sale('X6', 'x') j")" = "false|true|This bill has GST invoice $N. Cancel the invoice first, then the bill can be voided." ] || die "2. the till: $(q "SELECT till_void_sale('X6', 'x')")"
[ "$($PSQL -c "SELECT status || ref_id || kind FROM till_bill_exceptions")" = OPENX6REFUSED ] || die "2. the till's refusal is not filed"
no "$(q "SELECT delete_sale('X6', t(), u())")" P0001 "This bill has GST invoice $N. Its number has to stay in your series" BILL_IS_GST_INVOICE
[ "$(state X6 | cut -d' ' -f1,2,4)" = "false false false" ] || die "2. a refusal changed the bill: $(state X6)"
[ "$($PSQL -c "SELECT (SELECT sum(quantity) FROM inventory_balances), (SELECT count(*) FROM movement_log), (SELECT count(*) FROM sale_batch_consumption)")" = "$B" ] || die "2. a refused void moved stock"
# found by the bill's own link too, when the invoice does not name its bill
$PSQL -c "UPDATE invoices SET sale_id = NULL WHERE id = (SELECT invoice_id FROM sales WHERE id = 'X6')"
no "$(q "SELECT void_sale('X6', 'x', u())")" P0001 "This bill has GST invoice $N" BILL_IS_GST_INVOICE
$PSQL -c "UPDATE invoices SET status = 'CANCELLED' WHERE id = (SELECT invoice_id FROM sales WHERE id = 'X6')"
case "$(q "SELECT till_void_sale('X6', 'x')")" in *'"ok": true'*) ;; *) die "2. cancelled, by the till: $(q "SELECT till_void_sale('X6', 'x')")";; esac
[ "$(state X6)" = "true false CANCELLED false" ] || die "2. cancelled: $(state X6)"
[ "$($PSQL -c "SELECT status FROM till_bill_exceptions")" = RESOLVED ] || die "2. the till's refusal stays open"
make X8 > /dev/null;  $PSQL -c "UPDATE invoices SET deleted_at = now() WHERE sale_id = 'X8' AND id <> 'INV-X8'";  q "SELECT void_sale('X8', 'x', u())" > /dev/null
[ "$(state X8)" = "true false CANCELLED false" ] || die "2. a deleted GST invoice: $(state X8)"
# voided before this went in, with a GST invoice standing: a second void still does nothing
make X10 > /dev/null;  $PSQL -c "UPDATE sales SET voided_at = now() WHERE id = 'X10'";  [ -z "$(q "SELECT void_sale('X10', 'x', u())")" ] || die "2. voided already"
echo "ok 2  no GST invoice for a dead bill; no void, by app or till, of a bill with a GST invoice; automatic, cancelled, deleted ones do not hold it"

# ---- 3.
races > "$DIR/r1"
echo "      300 bills, both at once: bills; invoice made and the other refused; bill gone and the invoice refused; gone WITH a GST invoice; counter; deadlocks"
for w in 0 1; do sed "s/^/      $([ $w = 0 ] && echo before || echo after)  /" "$DIR/r$w"; done
awk -F'|' '$2 != 300 || $3 + $4 != 300 || $5 || $6 != $3 || $7 { bad = 1 } { n++; i += $3; g += $4 } END { exit bad || n != 7 || i < 10 || g < 100 }' "$DIR/r1" || die "3. not one winner each time: $(cat "$DIR"/said.*)"
awk -F'|' '$1 !~ /delete/ && $5 { n++ } $1 ~ /delete/ && $5 { bad = 1 } END { exit bad || n != 5 }' "$DIR/r0" || die "3. the fault did not show"
echo "ok 3  one winner for every bill; no number taken by a refused one"

# ---- 4.
[ -z "${WITH_232:-}" ] || $PSQL -1 -f "$UNDO_232" 2> "$DIR/err" || die "4. 20270232: $(cat "$DIR/err")"
for i in 1 2; do $PSQL -1 -f "$U" 2> "$DIR/err" || die "4. $(cat "$DIR/err")"
  $PSQL -c "$DEFS" | cmp -s - "$DIR/defs0" || die "4. undo is not exact"; done
for f in "$PU" "$HERE/one_invoice_per_bill_undo.sql"; do $PSQL -1 -f "$f" 2> "$DIR/err" || die "4. $(cat "$DIR/err")"; done
echo "ok 4  undone exactly, run twice; then 20270282 and 20270279 as well"
echo "ALL OK"
