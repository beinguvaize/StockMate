#!/bin/sh
# 20270279 on a throwaway local Postgres 17, never on Supabase. The database, the kinds of calls and
# the way two calls start together are those of same_document_waits_local.sh, cut out of it.
#
#   1. the bodies: as the repo has them with 20270141's line; the migration wants 20270274 first and
#      its bodies, runs twice, before and after 20270210's line, keeps the grants, and its one new
#      function is closed to every login
#   2. one bill turned into a GST invoice by two calls at once: how many invoices and numbers
#   3. a customer's payments, and a supplier's payments beside a delete or an edit of the purchase,
#      300 times each pair, before and after: deadlocks, and sums that are not what the rows say
#   4. 1,500 operations one after another: the same rows and the same answers
#   5. undone exactly
#
#   supabase/tests/one_invoice_per_bill_local.sh     (about 7 minutes)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54363).
eval "$(awk '/^# ---- 2\. with 20270272 alone/ { exit } { print }' "$(dirname "$0")/same_document_waits_local.sh")"
O="$MIG/20270279_one_invoice_per_bill.sql"
SEVEN="'convert_sale_to_invoice', 'settle_client_payment', 'settle_supplier_payment', 'settle_purchase_payment', 'delete_supplier_payment', 'edit_supplier_payment', 'offset_supplier_credit_note'"
DEFS=$(echo "$DEFS" | sed "s/proname IN (/proname IN ($SEVEN, '_hold_supplier_bills', /")

$PSQL -v j="$(cat "$REF/prod-tables.json")" <<'SQL' 2> "$DIR/err" || die "0. $(cat "$DIR/err")"
SET client_min_messages = warning;
CREATE TABLE IF NOT EXISTS invoice_counters (tenant_id uuid, series text, fy text, last_number bigint DEFAULT 0, updated_at timestamptz DEFAULT now(), PRIMARY KEY (tenant_id, series, fy));
ALTER TABLE client_payments ADD COLUMN IF NOT EXISTS allocated_to jsonb, ADD COLUMN IF NOT EXISTS for_sale_id text, ADD COLUMN IF NOT EXISTS for_bills text[];
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_index WHERE indrelid = 'supplier_payments'::regclass AND indisprimary) THEN ALTER TABLE supplier_payments ADD PRIMARY KEY (id); END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_index WHERE indrelid = 'suppliers'::regclass AND indisprimary) THEN ALTER TABLE suppliers ADD PRIMARY KEY (id); END IF;
END $$;
INSERT INTO users (id, tenant_id) SELECT u()::text, t() WHERE NOT EXISTS (SELECT 1 FROM users WHERE id = u()::text);
CREATE TABLE IF NOT EXISTS said (n int, a text, x text);
CREATE INDEX ON supplier_payments (supplier_id);  CREATE INDEX ON purchases (supplier_id);  CREATE INDEX ON invoices (sale_id);
SQL
{ echo 'SET client_min_messages = warning; SET check_function_bodies = off;'
  ref current_indian_fy next_invoice_number _fifo_replay_client_payments _trg_sales_recalc_outstanding _trg_payments_recalc_outstanding _client_balance \
      apply_supplier_advances settle_supplier_payment settle_purchase_payment delete_supplier_payment edit_supplier_payment offset_supplier_credit_note
  echo 'DROP FUNCTION IF EXISTS settle_client_payment(text, uuid, text, numeric, date, text, text, text);'
  echo 'DROP FUNCTION IF EXISTS settle_client_payment(text, uuid, text, numeric, date, text, text, text, text[]);'
  def settle_client_payment 20270132_collections_are_receipts.sql
  def convert_sale_to_invoice 20270197_record_convert_sale_to_invoice.sql
  for f in settle_client_payment settle_supplier_payment settle_purchase_payment delete_supplier_payment edit_supplier_payment offset_supplier_credit_note; do same_shop $f; done
} > "$DIR/pay_bodies.sql"
$PSQL -f "$DIR/pay_bodies.sql" 2> "$DIR/err" || die "0. $(cat "$DIR/err")"

$PSQL <<'SQL'
CREATE FUNCTION sup(e bigint) RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT md5('s' || e)::uuid::text $$;
DO $x$ BEGIN EXECUTE replace(pg_get_functiondef('act'::regproc), '  END CASE;', $n$
    WHEN 'invoice X' THEN RETURN convert_sale_to_invoice('X' || e, u(), NULL, 'Name', '32ABCDE1234F1Z5') ->> 'invoice_number';
    WHEN 'invoice X to C' THEN RETURN convert_sale_to_invoice('X' || e, u(), 'C' || e, 'Name', '32ABCDE1234F1Z5') ->> 'invoice_number';
    WHEN 'invoice K1' THEN RETURN convert_sale_to_invoice('K1-' || e, u(), 'C' || e, 'Name', '32ABCDE1234F1Z5') ->> 'invoice_number';
    WHEN 'invoice K1 to next' THEN RETURN convert_sale_to_invoice('K1-' || e, u(), 'C' || (e + 2), 'Name', '32ABCDE1234F1Z5') ->> 'invoice_number';
    WHEN 'edit K1' THEN PERFORM edit_sale('K1-' || e, mix(e, 0), 60, p_shop_id => 'C' || e, p_payment_method => 'CREDIT', p_payment_status => 'UNPAID', p_paid_amount => 0, p_user_id => u(), p_tenant_id => t());
    WHEN 'tick K2' THEN BEGIN PERFORM settle_client_payment('CP' || n, t(), 'C' || e, 30, '2026-12-07', 'CASH', p_bills => ARRAY['K2-' || e]);
      EXCEPTION WHEN invalid_parameter_value THEN RETURN SQLERRM; END;
    -- supplier e: credit bills B and O of two lines of 50 each, 30 paid on O-1 (PA), two notes of 40
    WHEN 'pay B' THEN PERFORM settle_purchase_payment('PB' || n, t(), sup(e), 'B' || e || '-1', 40, 'CASH', '2026-12-08');
    WHEN 'pay S' THEN PERFORM settle_supplier_payment('PS' || n, t(), sup(e), 130, 'CASH', '2026-12-08');
    WHEN 'unpay O' THEN PERFORM delete_supplier_payment(t(), 'PA' || e);
    WHEN 'repay O' THEN PERFORM edit_supplier_payment(t(), 'PA' || e, 170);
    WHEN 'note N' THEN PERFORM offset_supplier_credit_note(t(), 'N' || e);
    WHEN 'note M' THEN PERFORM offset_supplier_credit_note(t(), 'M' || e);
    WHEN 'edit SB' THEN PERFORM rebuy('B' || e, mix(e, 0), 7, sup(e), 'CREDIT');
    WHEN 'edit SO' THEN PERFORM rebuy('O' || e, mix(e, 0), 7, sup(e), 'CREDIT');
    WHEN 'sreturn B' THEN PERFORM process_purchase_return('PR' || n, t(), 'B' || e || '-1', sup(e)::uuid, 'x', mix(e, 0) -> 0 ->> 'id', 'x', 1, 5, 5, 'x', '2026-12-05', w());
    WHEN 'buy S' THEN PERFORM buy('Z' || n, mix(e, 0), sup(e), 'CREDIT');
  END CASE;$n$); END $x$;
CREATE PROCEDURE set_suppliers() LANGUAGE plpgsql SET enable_seqscan = off AS $$ DECLARE e int; BEGIN
  TRUNCATE purchases, suppliers, supplier_payments, purchase_returns, product_batches, processed_ops;
  FOR e IN SELECT generate_series(2, 600, 2) LOOP
    INSERT INTO suppliers (id, tenant_id, name, balance) VALUES (sup(e), t(), 'S' || e, 0);
    PERFORM buy('O' || e, mix(e, 0), sup(e), 'CREDIT');  PERFORM buy('B' || e, mix(e, 0), sup(e), 'CREDIT');
    PERFORM settle_purchase_payment('PA' || e, t(), sup(e), 'O' || e || '-1', 30, 'CASH', '2026-12-06');
    INSERT INTO purchase_returns (id, tenant_id, supplier_id, total_amount, quantity, date) SELECT k || e, t(), sup(e)::uuid, 40, 1, '2026-12-06' FROM unnest('{N,M}'::text[]) k;
    UPDATE suppliers SET balance = balance - 80 WHERE id = sup(e);
  END LOOP;
END $$;
SQL
# bills with more than one GST invoice; customers whose balance, or whose paid credit bills, are not what the receipts say;
# purchases whose paid amount is not the payments on it, or is more than the bill, or that are deleted with a payment;
# suppliers whose balance is not the bills less the payments and returns
WRONG="SELECT (SELECT count(*) FROM (SELECT 1 FROM invoices WHERE sale_id IS NOT NULL AND invoice_number LIKE 'INV/%' GROUP BY sale_id HAVING count(*) > 1) z)
  || '|' || (SELECT count(*) FROM clients c WHERE outstanding_balance IS DISTINCT FROM _client_balance(tenant_id, id)
       OR (SELECT COALESCE(sum(\"paidAmount\"), 0) FROM sales s WHERE s.\"shopId\" = c.id AND \"paymentMethod\" = 'CREDIT' AND voided_at IS NULL AND deleted_at IS NULL)
          <> LEAST((SELECT COALESCE(sum(amount), 0) FROM client_payments p WHERE p.client_id = c.id AND deleted_at IS NULL),
                   (SELECT COALESCE(sum(\"totalAmount\"), 0) FROM sales s WHERE s.\"shopId\" = c.id AND \"paymentMethod\" = 'CREDIT' AND voided_at IS NULL AND deleted_at IS NULL)))
  || '|' || (SELECT count(*) FROM purchases p, LATERAL (SELECT COALESCE(sum(amount), 0) AS a FROM supplier_payments sp WHERE sp.purchase_id = p.id AND sp.deleted_at IS NULL) x
       WHERE p.supplier_id IS NOT NULL AND (COALESCE(p.paid_amount, 0) <> x.a OR x.a > p.total_amount OR (p.deleted_at IS NOT NULL AND x.a > 0)))
  || '|' || (SELECT count(*) FROM suppliers s WHERE balance <> (SELECT COALESCE(sum(total_amount), 0) FROM purchases p WHERE p.supplier_id = s.id AND deleted_at IS NULL)
       - (SELECT COALESCE(sum(amount), 0) FROM supplier_payments p WHERE p.supplier_id = s.id AND deleted_at IS NULL AND payment_method <> 'CREDIT_NOTE')
       - (SELECT COALESCE(sum(total_amount), 0) FROM purchase_returns r WHERE r.supplier_id::text = s.id AND deleted_at IS NULL))"
pairs() { while IFS='|' read -r A B D; do
    case $D in sale:sale|void:void) K=true;; *) K=false;; esac
    $PSQL -c "CALL clients_on($K)" -c "TRUNCATE answers, clients, client_payments, invoices, invoice_counters, suppliers, supplier_payments, purchase_returns, purchases, processed_ops, failed"
    if [ "$D" = supplier ]; then $PSQL -c "CALL set_pair('sale', 'sale0')" -c "CALL set_suppliers()"
    else $PSQL -c "CALL set_pair('${D%:*}', '${D#*:}')"; [ "$D" != sale:sale ] || $PSQL -c "CALL set_clients()"; [ "$D" != void:void ] || $PSQL -c "INSERT INTO clients (id, tenant_id, name) SELECT 'C' || n, t(), 'C' FROM generate_series(2, 602) n"; fi > /dev/null
    $PSQL -c "UPDATE pair SET one = '$A', two = '$B'" -c "TRUNCATE failed" -c "VACUUM ANALYZE" -c "ALTER SEQUENCE turn RESTART 2"
    [ "$($PSQL -c "$WRONG")" = "0|0|0|0" ] || die "3. $A with $B: not right to begin with: $($PSQL -c "$WRONG")"
    echo "SELECT same_turn();" > "$DIR/turn.sql"
    "$BIN/pgbench" -n -c 2 -j 2 -t 300 -f "$DIR/turn.sql" -h 127.0.0.1 -p "$PORT" -U postgres postgres > "$DIR/bench" 2>&1 || die "$A with $B: $(grep -m3 -i error "$DIR/bench")"
    echo "$A + $B|$($PSQL -c "SELECT count(*) FROM failed")|$($PSQL -c "$WRONG")"
    $PSQL -c "SELECT what, regexp_replace(answer, '[0-9.]+', '#', 'g'), count(*) FROM answers GROUP BY 1, 2 ORDER BY 1, 2" > "$DIR/ans.$1.$(echo "$A.$B" | tr ' ' _)"
    case "$A" in "invoice"*) $PSQL -c "SELECT count(DISTINCT invoice_number) || ' numbers for ' || count(DISTINCT sale_id) || ' bills, counter at ' || (SELECT COALESCE(max(last_number), 0) FROM invoice_counters) FROM invoices WHERE invoice_number LIKE 'INV/%'" > "$DIR/num.$1.$(echo "$A.$B" | tr ' ' _)";; esac
    $PSQL -c "SELECT DISTINCT left(what, 600) FROM failed LIMIT 1" > "$DIR/dead.$1.$(echo "$A.$B" | tr ' ' _)"
  done <<'LIST'
invoice X|invoice X|void:void
invoice X to C|invoice X to C|void:void
invoice K1|invoice K1|sale:sale
invoice K1 to next|invoice K1 to next|sale:sale
invoice X|void X|void:void
invoice K1|void K1|sale:sale
invoice K1|edit K1|sale:sale
invoice K1|delete K1|sale:sale
invoice K1|void K2|sale:sale
invoice K1|pay K|sale:sale
pay K|pay K|sale:sale
tick K2|void K2|sale:sale
tick K2|tick K2|sale:sale
pay K|void K1|sale:sale
pay K|delete K1|sale:sale
pay K|undo K3|sale:sale
pay K|pay K2|sale:sale
pay K|sale K|sale:sale
pay B|delete B|supplier
pay B|edit SB|supplier
pay B|sreturn B|supplier
pay B|pay B|supplier
pay S|delete B|supplier
pay S|edit SB|supplier
pay S|edit SO|supplier
pay S|sreturn B|supplier
pay S|pay S|supplier
pay S|pay B|supplier
pay S|buy S|supplier
unpay O|edit SO|supplier
unpay O|pay S|supplier
unpay O|unpay O|supplier
repay O|edit SO|supplier
repay O|delete B|supplier
repay O|repay O|supplier
repay O|pay S|supplier
note N|note M|supplier
note N|note N|supplier
note N|pay S|supplier
note N|pay B|supplier
note N|delete B|supplier
note N|edit SB|supplier
LIST
}

# 1,500 operations, each committed on its own; refused ones are in it too
cat > "$DIR/one.sql" <<'SQL'
SET client_min_messages = warning;
CALL clients_on(true);
SELECT wipe();  TRUNCATE purchases, purchase_returns, suppliers, supplier_payments, clients, client_payments, invoices, invoice_counters, processed_ops, said;
SELECT setseed(0.279);
INSERT INTO suppliers (id, tenant_id, name, balance) SELECT sup(i), t(), 'S' || i, 0 FROM generate_series(1, 3) i;
INSERT INTO clients (id, tenant_id, name) SELECT 'C' || i, t(), 'C' || i FROM generate_series(1, 4) i;
INSERT INTO products (id, tenant_id, name, "costPrice", stock) SELECT 'P' || i, t(), 'P' || i, 10, 0 FROM generate_series(1, 9) i;
INSERT INTO inventory_balances (location_id, product_id, tenant_id, quantity) SELECT w(), 'P' || i, t(), 9000 FROM generate_series(1, 9) i;
DROP TABLE IF EXISTS todo;
CREATE UNLOGGED TABLE todo AS SELECT n, 1 + floor(random() * 14)::int AS k, 1 + floor(random() * n)::int AS b, 1 + floor(random() * 120)::numeric AS q, random() AS r, 1 + floor(random() * 4)::int AS c FROM generate_series(1, 1500) n;
CREATE OR REPLACE FUNCTION pay_one(n int, k int, b int, q numeric, r float8, c int) RETURNS void LANGUAGE plpgsql AS $$
DECLARE a text; x text := 'ok'; v text; d date := date '2026-12-01' + n; BEGIN
  BEGIN
    IF n < 40 OR k <= 3 THEN a := 'sale';  PERFORM process_sale('S' || n, CASE WHEN r < 0.8 THEN 'C' || c END, jsonb_build_array(li('P' || (1 + b % 9))), 100, CASE WHEN r < 0.5 THEN 'CREDIT' ELSE 'CASH' END, CASE WHEN r < 0.6 THEN 'UNPAID' ELSE 'PAID' END, d::text, u(), p_tenant_id => t(), p_paid_amount => CASE WHEN r < 0.6 THEN 0 ELSE 100 END);
    ELSIF k <= 5 THEN a := 'buy';  PERFORM buy('B' || n, jsonb_build_array(li('P' || (1 + b % 9)), li('P' || (1 + n % 9))), sup(1 + n % 3), CASE WHEN r < 0.8 THEN 'CREDIT' ELSE 'CASH' END);
      UPDATE purchases SET created_at = created_at + n * interval '1 minute' WHERE bill_id = 'B' || n;   -- the oldest bill is one bill
    ELSIF k = 6 THEN a := 'invoice';  SELECT id INTO v FROM sales ORDER BY abs(substr(id, 2)::int - b), id LIMIT 1;
      x := convert_sale_to_invoice(v, CASE WHEN r < 0.05 THEN t() ELSE u() END, CASE WHEN r < 0.5 THEN 'C' || c END, 'N', CASE WHEN r > 0.95 THEN ' ' ELSE '32abcde1234f1z5' END, 'a', 'Kerala', CASE WHEN r > 0.8 THEN 'GST' ELSE 'INV' END, 7, 'n', '9')::text;
    ELSIF k <= 8 THEN a := 'collect';  SELECT id INTO v FROM sales ORDER BY abs(substr(id, 2)::int - b), id LIMIT 1;
      x := settle_client_payment('CP' || CASE WHEN r > 0.9 THEN n / 2 ELSE n END, t(), 'C' || c, CASE WHEN r < 0.03 THEN 0 ELSE q END, d, CASE WHEN r BETWEEN 0.03 AND 0.06 THEN 'CREDIT' ELSE 'UPI' END, 'n', 'x', CASE WHEN r BETWEEN 0.3 AND 0.7 THEN ARRAY[v] END)::text;
    ELSIF k = 9 THEN a := 'pay bill';  SELECT id INTO v FROM purchases WHERE r < 0.2 OR total_amount - COALESCE(paid_amount, 0) > 0.005 ORDER BY abs(substr(split_part(id, '-', 1), 2)::int - b), id LIMIT 1;
      PERFORM settle_purchase_payment('PB' || n, t(), (SELECT supplier_id FROM purchases WHERE id = v), v, LEAST(q / 3, 60), 'CASH', d);
    ELSIF k = 10 THEN a := 'pay supplier';  PERFORM settle_supplier_payment('PS' || CASE WHEN r > 0.9 THEN n / 2 ELSE n END, t(), sup(1 + c % 3), q * 2, 'UPI', d, 'r', 'n');
    ELSIF k <= 12 THEN SELECT id INTO v FROM supplier_payments WHERE deleted_at IS NULL OR r < 0.1 ORDER BY abs(EXTRACT(day FROM date::timestamp - '2026-12-01')::int - b), date, amount, purchase_id LIMIT 1;
      IF k = 11 THEN a := 'unpay';  x := delete_supplier_payment(t(), v)::text;
      ELSE a := 'repay';  PERFORM edit_supplier_payment(t(), v, q, 'CASH', d); END IF;
    ELSIF r < 0.5 THEN a := 'note';  INSERT INTO purchase_returns (id, tenant_id, supplier_id, total_amount, quantity, date) VALUES ('N' || n, t(), sup(1 + c % 3)::uuid, q, 1, d);
      x := offset_supplier_credit_note(t(), 'N' || n)::text;
    ELSE a := 'void';  SELECT id INTO v FROM sales ORDER BY abs(substr(id, 2)::int - b), id LIMIT 1;  PERFORM void_sale(v, 'x', u()); END IF;
  EXCEPTION WHEN OTHERS THEN x := SQLSTATE || ' ' || SQLERRM; END;
  INSERT INTO said VALUES (n, a, regexp_replace(x, 'SUPP-[0-9A-F]{8}', 'SUPP-x', 'g'));
END $$;
DO $$ DECLARE d record; BEGIN FOR d IN SELECT * FROM todo ORDER BY n LOOP PERFORM pay_one(d.n, d.k, d.b, d.q, d.r, d.c);  COMMIT; END LOOP; END $$;
SELECT 'said', s::text FROM said s;
SELECT 'sale', id, "shopId", "paidAmount", "paymentStatus", receipt_paid, invoice_id, voided_at IS NULL, "customerInfo", "lastPaymentDate" FROM sales;
SELECT 'invoice', to_jsonb(i) - (CASE WHEN invoice_number LIKE 'INV-%' THEN '{created_at,updated_at,date}' ELSE '{created_at,updated_at}' END)::text[] FROM invoices i;
SELECT 'counter', series, fy, last_number FROM invoice_counters;
SELECT 'receipt', to_jsonb(p) - '{created_at,updated_at}'::text[] FROM client_payments p;
SELECT 'client', id, outstanding_balance FROM clients;
SELECT 'purchase', id, paid_amount, deleted_at IS NULL FROM purchases;
SELECT 'payment', regexp_replace(id, 'SUPP-[0-9A-F]{8}', 'SUPP-x'), supplier_id, supplier_name, amount, payment_method, date, reference_no, regexp_replace(note, 'SUPP-[0-9A-F]{8}', 'SUPP-x'), purchase_id, deleted_at IS NULL FROM supplier_payments;
SELECT 'supplier', id, balance FROM suppliers;
CALL clients_on(false);
SQL
one() { $PSQL -f "$DIR/one.sql" > "$DIR/one.$1" 2> "$DIR/err" && [ ! -s "$DIR/err" ] || die "4. $(head -5 "$DIR/err")"; LC_ALL=C sort -o "$DIR/one.$1" "$DIR/one.$1"; }

# ---- before
for f in 20270261_first_sales_at_once 20270262_first_stock_at_once 20270265_stock_rows_in_one_order 20270272_stock_rows_in_one_order_2; do $PSQL -1 -f "$MIG/$f.sql" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"; done
$PSQL -1 -f "$O" > "$DIR/err" 2>&1 && die "1. it ran without 20270274"
grep -q 'apply 20270274 first' "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -1 -f "$N" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"
[ "${WITH_277:-yes}" = no ] || { for f in _recalc_outstanding_for_client recost_purchase_batches edit_purchase edit_purchase_bill; do closed $f | $PSQL; done; $PSQL -1 -f "$MIG/20270277_sums_after_the_wait.sql" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"; }
$PSQL -c "$DEFS" > "$DIR/defs0"
pairs before > "$DIR/w0"
one before
for a in sale buy invoice collect 'pay bill' 'pay supplier' unpay repay note void; do
  [ "$(grep -E "^said\|\([0-9]+,\"?$a\"?," "$DIR/one.before" | grep -cvE ',"?[0-9A-Z]{5} ')" -ge 20 ] || die "4. too few $a: $(grep -E "^said\|\([0-9]+,\"?$a" "$DIR/one.before" | head -5)"
done

# ---- 1. the migration
marker() { $PSQL -c "DO \$x\$ DECLARE f text; BEGIN FOREACH f IN ARRAY ARRAY[$SEVEN] LOOP CONTINUE WHEN f = 'convert_sale_to_invoice';
  EXECUTE CASE WHEN '$1' = 'in' THEN regexp_replace(pg_get_functiondef(f::regproc), '\\n(begin)\\n', format(E'\\n\\\\1\\n  IF COALESCE(current_setting(''app.plan_lock_open'', true), '''') = '''' THEN PERFORM set_config(''app.plan_lock_open'', %L, true); END IF;  -- plan lock: open RPC (20270210)\\n', f), 'i')
    ELSE regexp_replace(pg_get_functiondef(f::regproc), E'\\n  IF COALESCE\\\\(current_setting\\\\(''app.plan_lock_open''[^\\n]*', '') END; END LOOP; END \$x\$"; }
marker in
[ "$($PSQL -c "SELECT count(*) FROM pg_proc WHERE prosrc LIKE '%plan lock: open RPC%'")" = 6 ] || die "1. 20270210's line did not go in"
$PSQL -1 -f "$O" 2> "$DIR/err" || die "1. after 20270210's line: $(cat "$DIR/err")"
marker out;  $PSQL -c "$DEFS" > "$DIR/defs2"
$PSQL -1 -f "$HERE/one_invoice_per_bill_undo.sql" 2> "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs0" || die "1. not as before with 20270210's line"
$PSQL -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('edit_supplier_payment'::regproc), 'Amount must be positive', 'The amount must be positive'); END \$x\$"
$PSQL -1 -f "$O" > "$DIR/err" 2>&1 && die "1. it changed a body it was not written for"
grep -q 'not the body this was written for' "$DIR/err" || die "1. $(cat "$DIR/err")"
$PSQL -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('edit_supplier_payment'::regproc), 'The amount must be positive', 'Amount must be positive'); END \$x\$"
$PSQL -c "$DEFS" | cmp -s - "$DIR/defs0" || die "1. a refused run changed something"
for i in 'held first' 'already has it'; do $PSQL -1 -f "$O" 2> "$DIR/notes" || die "1. $(cat "$DIR/notes")"
  [ "$(grep -c "$i" "$DIR/notes")" = 7 ] || die "1. $(cat "$DIR/notes")"
  $PSQL -c "$DEFS" | cmp -s - "$DIR/defs2" || die "1. not the same with and without 20270210's line, or after a second run"; done
[ "$($PSQL -c "SELECT bool_or(has_function_privilege(r, '_hold_supplier_bills(uuid, text, text)', 'EXECUTE')) FROM unnest('{anon,authenticated}'::text[]) r")" = f ] || die "1. a login can call the new function"
echo "ok 1  seven functions, one place each, and one new one no login can call; wants 20270274 first; before or after 20270210; run twice"

# ---- 2 and 3. at once
pairs after > "$DIR/w1"
echo "      two GST invoices for one bill, 300 bills, both calls at once: before | after"
for f in "$DIR"/num.before.*; do b=${f#*num.before.}; echo "      $b: $(cat "$f") | $(cat "$DIR/num.after.$b")"; done
echo "      300 at once: deadlocks; bills with two invoices, customers, purchases, suppliers wrong | the same after"
paste -d'|' "$DIR/w0" "$DIR/w1" | awk -F'|' '{ printf "      %-40s %4d; %4d %4d %4d %4d | %4d; %4d %4d %4d %4d\n", $1, $2, $3, $4, $5, $6, $8, $9, $10, $11, $12 }'
# the fault shows without it, and is gone with it
for p in 'invoice X + invoice X' 'invoice X to C + invoice X to C' 'invoice K1 + invoice K1' 'invoice K1 to next + invoice K1 to next'; do
  [ "$(grep "^$p|" "$DIR/w0" | cut -d'|' -f3)" -gt 100 ] || die "2. the fault did not show: $p"
  f="$DIR/ans.after.$(echo "$p" | sed 's/ + /./' | tr ' ' _)"
  [ "$(cut -d'|' -f3 "$f")" = 600 ] || die "2. not every call was answered with a number: $(cat "$f")"; done
for f in "$DIR"/num.after.*; do [ "$(cat "$f")" = "300 numbers for 300 bills, counter at 300" ] || die "2. $f: $(cat "$f")"; done
echo "ok 2  one invoice and one number for each bill, none skipped; both calls answer with it"
for p in 'pay K + pay K|4' 'note N + note M|5' 'note N + pay S|5'; do [ "$(grep "^${p%|*}|" "$DIR/w0" | cut -d'|' -f"${p##*|}")" -gt 100 ] || die "3. the fault did not show: $p"; done
[ "$(grep '^unpay O + pay S|' "$DIR/w0" | cut -d'|' -f2)" -gt 30 ] || die "3. the deadlocks did not show"
[ -z "$(awk -F'|' '$3 + $4 + $5 + $6 != 0' "$DIR/w1")" ] || die "3. something is wrong"
# a payment on one bill beside a payment on account can still lock out (20270237)
[ -z "$(awk -F'|' '$2 != 0 && $1 != "pay K + pay K2"' "$DIR/w1")" ] || die "3. locked each other out: $(cat "$DIR"/dead.after.* | head -20)"
echo "ok 3  every sum right, no call refused by a lock"

# ---- 4. nothing else changed
one after
cmp "$DIR/one.before" "$DIR/one.after" || die "4. $(diff "$DIR/one.before" "$DIR/one.after" | head)"
echo "ok 4  1,500 operations one after another: all $(wc -l < "$DIR/one.after" | tr -d ' ') rows and answers the same"

# ---- 5. undone
for i in 1 2; do $PSQL -1 -f "$HERE/one_invoice_per_bill_undo.sql" 2> "$DIR/err" || die "5. $(cat "$DIR/err")"
  $PSQL -c "$DEFS" | cmp -s - "$DIR/defs0" || die "5. undo is not exact"; done
echo "ok 5  undone exactly, run twice"
echo "ALL OK"
