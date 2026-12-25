#!/bin/sh
# 20270282 on a throwaway local Postgres 17, never on Supabase. The database and the way two calls start
# together are those of one_invoice_per_bill_local.sh (and so same_document_waits_local.sh), cut out of it.
#
#   1. wants 20270279 first, runs twice, keeps grants, refuses another body
#   2. one call: a GST invoice for a voided, a deleted and a put back bill; a void of a bill that has one
#   3. void, till void and delete beside "make the GST invoice" of the same bill, 300 bills each, before and after
#   4. undone exactly
#
#   supabase/tests/no_invoice_for_dead_bill_local.sh     (about 2 minutes)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54363).
eval "$(awk '/^# 1,500 operations, each committed/ { exit } { print }' "$(dirname "$0")/one_invoice_per_bill_local.sh")"
V="$MIG/20270282_no_invoice_for_dead_bill.sql";  U="$HERE/no_invoice_for_dead_bill_undo.sql"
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
$PSQL -1 -f "$V" > "$DIR/err" 2>&1 && die "1. it ran without 20270279"
grep -q 'apply 20270279 first' "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -1 -f "$O" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"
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
sw convert_sale_to_invoice 'not found for tenant' 'is not of tenant'
$PSQL -1 -f "$V" > "$DIR/err" 2>&1 && die "1. it changed a body it was not written for"
grep -q 'convert_sale_to_invoice is not the body this was written for' "$DIR/err" || die "1. $(cat "$DIR/err")"
sw convert_sale_to_invoice 'is not of tenant' 'not found for tenant'
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs0" || die "1. a refused run changed something"
$PSQL -1 -f "$V" 2> "$DIR/err" || die "1. $(cat "$DIR/err")";  $PSQL -c "$DEFS" > "$DIR/defs1"
$PSQL -1 -f "$V" 2> "$DIR/err" || die "1. $(cat "$DIR/err")";  [ "$(grep -c 'already has it' "$DIR/err")" = 1 ] || die "1. $(cat "$DIR/err")"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs1" || die "1. the second run changed something"
$PSQL -1 -f "$HERE/one_invoice_per_bill_undo.sql" > "$DIR/err" 2>&1 && die "1. 20270279 was undone under it"
echo "ok 1  wants 20270279 first, one place each, run twice, another body refused, 20270279 cannot be undone under it"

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
# not covered: a bill that has its GST invoice is voided as before, and the invoice stays
q "SELECT void_sale('X6', 'x', u())" > /dev/null
[ "$(state X6)|$($PSQL -c "SELECT status <> 'CANCELLED' AND deleted_at IS NULL FROM invoices WHERE sale_id = 'X6' AND id <> 'INV-X6'")" = "true false CANCELLED false|t" ] || die "2. a void after the invoice: $(state X6)"
echo "ok 2  no GST invoice for a dead bill, no number taken; one that was put back gets it; a void after the invoice is as before"

# ---- 3.
races > "$DIR/r1"
echo "      300 bills, both at once: bills; invoice made and the void or delete refused; bill gone and the invoice refused; gone WITH a GST invoice; counter; deadlocks"
for w in 0 1; do sed "s/^/      $([ $w = 0 ] && echo before || echo after)  /" "$DIR/r$w"; done
# after: a bill gone with a GST invoice is one whose invoice was made first; a delete is refused then
awk -F'|' '$2 != 300 || $3 + $4 + $5 != 300 || $6 != $3 + $5 || $7 || ($1 ~ /delete/ && $5) || ($1 !~ /delete/ && $3) { bad = 1 } { n++; g += $4 } END { exit bad || n != 7 || g < 100 }' "$DIR/r1" || die "3. $(cat "$DIR"/said.*)"
awk -F'|' '$5 { n++ } END { exit n != 7 }' "$DIR/r0" || die "3. the fault did not show"
echo "ok 3  no GST invoice after the bill was gone; no number taken by a refused one"

# ---- 4.
for i in 1 2; do $PSQL -1 -f "$U" 2> "$DIR/err" || die "4. $(cat "$DIR/err")"
  $PSQL -c "$DEFS" | cmp -s - "$DIR/defs0" || die "4. undo is not exact"; done
$PSQL -1 -f "$HERE/one_invoice_per_bill_undo.sql" 2> "$DIR/err" || die "4. $(cat "$DIR/err")"
echo "ok 4  undone exactly, run twice; then 20270279 as well"
echo "ALL OK"
