#!/bin/sh
# 20270284 on a throwaway local Postgres 17, never on Supabase. The database and the way two calls start
# together are those of one_invoice_per_bill_local.sh, cut out of it.
#
#   1. wants 20270282 first, runs twice, keeps grants, refuses another body; 20270282 cannot be undone under it
#   2. one call: a new customer with the invoice; refused, or an invoice already there: nobody added;
#      a customer who exists is not touched; the same id again; before it, such an id is refused;
#      a deleted customer and one not in the shop's list are refused, no number taken; an empty id is none
#   3. 300 bills each, both at once: the same try twice; the try beside a void, a till void, a delete;
#      the invoice beside the delete of its customer
#   4. undone exactly
#
#   supabase/tests/new_customer_with_invoice_local.sh     (about a minute)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54363).
eval "$(awk '/^# 1,500 operations, each committed/ { exit } { print }' "$(dirname "$0")/one_invoice_per_bill_local.sh")"
V="$MIG/20270284_new_customer_with_invoice.sql";  U="$HERE/new_customer_with_invoice_undo.sql"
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
$PSQL -c "ALTER TABLE invoices ADD CONSTRAINT invoices_client_id_fkey FOREIGN KEY (client_id) REFERENCES clients(id) NOT VALID" -c "ALTER TABLE clients ADD COLUMN IF NOT EXISTS phone text, ADD COLUMN IF NOT EXISTS address text, ADD COLUMN IF NOT EXISTS gst_no text, ADD COLUMN IF NOT EXISTS gstin text, ADD COLUMN IF NOT EXISTS state text"
$PSQL -1 -f "$O" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -1 -f "$V" > "$DIR/err" 2>&1 && die "1. it ran without 20270282"
grep -q 'apply 20270282 first' "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -1 -f "$P" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -c "$DEFS" > "$DIR/defs0"

# ---- 3. at once. What each line counts is in the heading printed below
RACES='invoice X to C|invoice X to C
invoice X to C|void X
invoice X to C|till void X
invoice X to C|delete X
invoice X to C|drop C'
# 300 bills of nobody; the customer C<n> named by each call does not exist (beside "drop C" they do)
$PSQL <<'SQL'
DO $x$ BEGIN EXECUTE replace(pg_get_functiondef('act'::regproc), '  END CASE;', $n$
    WHEN 'drop C' THEN UPDATE clients SET deleted_at = now() WHERE id = 'C' || e;
  END CASE;$n$); END $x$;
SQL
races() { echo "$RACES" | while IFS='|' read -r A B; do
    $PSQL -c "CALL clients_on(false)" -c "TRUNCATE answers, clients, client_payments, invoices, invoice_counters, processed_ops, failed" -c "CALL set_pair('void', 'void')" > /dev/null
    $PSQL -c "INSERT INTO invoices (id, tenant_id, sale_id, invoice_number, status) SELECT 'INV-' || id, t(), id, 'INV-' || id, 'SENT' FROM sales ON CONFLICT DO NOTHING"
    [ "$B" != 'drop C' ] || $PSQL -c "INSERT INTO clients (id, tenant_id, name) SELECT 'C' || substr(id, 2), t(), 'C' FROM sales"
    $PSQL -c "UPDATE pair SET one = '$A', two = '$B'" -c "TRUNCATE failed" -c "VACUUM ANALYZE" -c "ALTER SEQUENCE turn RESTART 2"
    echo "SELECT same_turn();" > "$DIR/turn.sql"
    "$BIN/pgbench" -n -c 2 -j 2 -t 300 -f "$DIR/turn.sql" -h 127.0.0.1 -p "$PORT" -U postgres postgres > "$DIR/bench" 2>&1 || die "$A with $B: $(grep -m3 -i error "$DIR/bench")"
    $PSQL -c "WITH b AS (SELECT s.id, (SELECT count(*) FROM invoices i WHERE i.sale_id = s.id AND i.id <> 'INV-' || s.id AND i.client_id = 'C' || substr(s.id, 2)) AS inv,
                                (SELECT count(*) FROM clients c WHERE c.id = 'C' || substr(s.id, 2)) AS cust FROM sales s WHERE s.id IN (SELECT 'X' || e FROM answers))
      SELECT '$A + $B', count(*), count(*) FILTER (WHERE inv = 1 AND cust = 1), count(*) FILTER (WHERE inv = 0 AND cust = 0), count(*) FILTER (WHERE inv <> cust OR inv > 1),
        (SELECT COALESCE(max(last_number), 0) FROM invoice_counters), (SELECT count(*) FROM failed) FROM b"
    $PSQL -c "SELECT what, regexp_replace(answer, '[0-9]+', '#', 'g'), count(*) FROM answers GROUP BY 1, 2 ORDER BY 1, 2" > "$DIR/said.$(echo "$A.$B" | tr ' ' _)"
  done; }
fresh() { $PSQL -c "CALL clients_on(false)" -c "TRUNCATE answers, clients, invoices, invoice_counters, failed, till_bill_exceptions" -c "CALL set_pair('void', 'void')" > /dev/null; }
q() { $PSQL -v VERBOSITY=verbose -c "$1" 2>&1 || true; }
make() { q "SELECT convert_sale_to_invoice('$1', u(), '$2', '$3', '32abcde1234f1z5', 'Road 1', 'Kerala', p_phone => '98') ->> 'invoice_number'"; }
no() { case "$1" in *"$2: $3"*) ;; *) die "2. wanted $3, got $1";; esac; }
tally() { $PSQL -c "SELECT (SELECT count(*) FROM clients) || '|' || (SELECT count(*) FROM invoices) || '|' || (SELECT COALESCE(max(last_number), 0) FROM invoice_counters)"; }
fresh;  no "$(make X2 NEW1 'New Buyer')" 23503 'insert or update on table "invoices" violates foreign key constraint "invoices_client_id_fkey"'
[ "$(tally)" = "0|0|0" ] || die "2. before: $(tally)"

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
$PSQL -1 -f "$PU" > "$DIR/err" 2>&1 && die "1. 20270282 was undone under it"
echo "ok 1  wants 20270282 first, one place, run twice, another body refused, 20270282 cannot be undone under it"

# ---- 2. one call
fresh;  N=$(make X2 NEW1 ' New Buyer ')
case "$N" in INV/*/0001) ;; *) die "2. made: $N";; esac
[ "$($PSQL -c "SELECT c.name, c.gstin, c.gst_no, c.phone, c.address, c.state, c.outstanding_balance::int, c.tenant_id = t(), i.client_id, s.\"shopId\" FROM clients c, invoices i, sales s WHERE i.sale_id = 'X2' AND s.id = 'X2'")" = "New Buyer|32ABCDE1234F1Z5|32ABCDE1234F1Z5|98|Road 1|Kerala|0|t|NEW1|NEW1" ] || die "2. the customer: $($PSQL -c "SELECT * FROM clients")"
[ "$(make X2 NEW1 'New Buyer')" = "$N" ] || die "2. the same try again"
[ "$(make X2 NEW2 'New Buyer')" = "$N" ] || die "2. asked for again with another new customer"
[ "$(tally)" = "1|1|1" ] || die "2. somebody was added for an invoice already there: $(tally)"
q "SELECT void_sale('X4', 'x', u()), delete_sale('X6', t(), u())" > /dev/null
no "$(make X4 NEW4 'New Buyer')" 22023 'This bill was voided, so a GST invoice cannot be made for it.'
no "$(make X6 NEW6 'New Buyer')" 22023 'This bill was deleted, so a GST invoice cannot be made for it.'
[ "$(tally)" = "1|1|1" ] || die "2. a refusal left somebody: $(tally)"
make X8 NEW1 'Another name' > /dev/null
[ "$($PSQL -c "SELECT name FROM clients")|$(tally)" = "New Buyer|1|2|2" ] || die "2. a customer who exists: $(tally)"
no "$(make X10 NEW10 ' ')" 22023 "This customer is not in the shop's list"
q "SELECT convert_sale_to_invoice('X10', u(), NULL, 'Name', '32ABCDE1234F1Z5')" > /dev/null
[ "$(tally)" = "1|3|3" ] || die "2. without a customer: $(tally)"
$PSQL -c "INSERT INTO clients (id, tenant_id, name, deleted_at) VALUES ('GONE', t(), 'Gone', now()), ('ELSE', 'e0000000-0000-0000-0000-0000000000ee', 'Else', NULL)" > /dev/null
$PSQL -c "SELECT * FROM clients WHERE id IN ('GONE', 'ELSE') ORDER BY id" > "$DIR/c0";  T=$(tally)
for n in 'New Buyer' ' '; do
  no "$(make X12 GONE "$n")" 22023 'This customer was deleted, so a GST invoice cannot be made for them.'
  no "$(make X12 ELSE "$n")" 22023 "This customer is not in the shop's list, so a GST invoice cannot be made for them."
done
[ "$(tally)" = "$T" ] && [ "$($PSQL -c "SELECT \"shopId\" IS NULL AND invoice_id IS NULL FROM sales WHERE id = 'X12'")" = t ] || die "2. a refused customer: $(tally)"
$PSQL -c "SELECT * FROM clients WHERE id IN ('GONE', 'ELSE') ORDER BY id" | cmp -s - "$DIR/c0" || die "2. a refused customer was changed"
case "$(make X2 GONE 'New Buyer')" in "$N") ;; *) die "2. the invoice already there, asked for with a deleted customer";; esac
$PSQL -c "UPDATE clients SET deleted_at = NULL WHERE id = 'GONE'" > /dev/null
case "$(make X12 GONE ' ')" in INV/*) ;; *) die "2. put back: $(make X12 GONE ' ')";; esac
T=$($PSQL -c "SELECT count(*) FROM clients")
for i in "X14:" "X16:  "; do
  case "$(make "${i%%:*}" "${i#*:}" 'New Buyer')" in INV/*) ;; *) die "2. an empty id: $(make "${i%%:*}" "${i#*:}" 'New Buyer')";; esac
  [ "$($PSQL -c "SELECT i.client_id IS NULL, i.client_name, s.\"shopId\" IS NULL FROM invoices i JOIN sales s ON s.id = i.sale_id WHERE s.id = '${i%%:*}' AND i.id = s.invoice_id")" = "t|New Buyer|t" ] || die "2. the invoice of an empty id"
done
[ "$($PSQL -c "SELECT count(*) FROM clients")" = "$T" ] || die "2. an empty id added a customer"
echo "ok 2  the new customer comes with the invoice; refused, or an invoice already there: nobody; one who exists is not touched"

# ---- 3.
races > "$DIR/r1"
echo "      300 bills, both at once: bills; invoice and its customer; neither; one without the other, or two; counter; deadlocks"
sed "s/^/      /" "$DIR/r1"
D=$(awk -F'|' '/This customer was deleted/ { n += $3 } END { print n + 0 }' "$DIR/said.invoice_X_to_C.drop_C")
awk -F'|' -v d="$D" '/drop C/ { if ($2 != 300 || $3 + $5 != 300 || $5 != d || $6 != $3 || $7) bad = 1; n++; next }
  $2 != 300 || $3 + $4 != 300 || $5 || $6 != $3 || $7 || (NR == 1 && $3 != 300) { bad = 1 } { n++; g += $4 } END { exit bad || n != 5 || g < 100 }' "$DIR/r1" || die "3. $(cat "$DIR"/said.*)"
echo "ok 3  the customer is there when the invoice is, and only then; beside their delete, $D refused and the rest made first"

# ---- 4.
for i in 1 2; do $PSQL -1 -f "$U" 2> "$DIR/err" || die "4. $(cat "$DIR/err")"
  $PSQL -c "$DEFS" | cmp -s - "$DIR/defs0" || die "4. undo is not exact"; done
for f in "$PU" "$HERE/one_invoice_per_bill_undo.sql"; do $PSQL -1 -f "$f" 2> "$DIR/err" || die "4. $(cat "$DIR/err")"; done
echo "ok 4  undone exactly, run twice; then 20270282 and 20270279 as well"
echo "ALL OK"
