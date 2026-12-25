#!/bin/sh
# settle_sale_payment and a bill that owes nothing (20270259), on a throwaway
# local Postgres 17, never on Supabase. The functions and triggers that move the
# money are the recorded ones, read out of their migrations; settle_sale_payment
# is the body 20270237 and 20270240 leave (bill_already_paid_body.sql, md5
# checked). The tables hold only the columns those touch.
#
#   1. before: a paid bill answers success with nothing recorded (the fault)
#   2. after: refused, and nothing at all is written
#   3. a retry of the payment that paid the bill is still a duplicate; part
#      payments are capped; bills that owe: the same answers and the same rows
#   4. two connections: two tills taking the last of a bill, one is refused;
#      the same press sent twice at once is one payment
#   5. refuses without 20270240; goes in and out with 20270210's line there too;
#      one version, same settings and grants; a second run changes nothing; the
#      undo puts the old body back
#
#   supabase/tests/bill_already_paid_local.sh
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54359).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PG_TEST_PORT:-54359}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG="$HERE/../migrations"
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17 at $BIN" >&2; exit 2; }
DIR=$(mktemp -d "${TMPDIR:-/tmp}/billpaid.XXXXXX")
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale=C >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w \
  -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off -c TimeZone=UTC" start >/dev/null
PSQL="$BIN/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d postgres"
die() { echo "FAIL $*" >&2; exit 1; }

# fn NAME FILE: the last definition of a function in a migration
fn() {
  awk -v n="public.$1(" '
    /^CREATE (OR REPLACE )?FUNCTION/ && index($0, n) { on = 1; out = "" }
    on { out = out $0 "\n"; if ($0 ~ /\$(function|fn)\$;?$/ && $0 !~ /^ *AS /) { on = 0; last = out } }
    END { sub(/;?\n$/, ";\n", last); printf "%s", last }' "$MIG/$2" > "$DIR/fn.sql"
  [ -s "$DIR/fn.sql" ] || die "function $1 not found in $2"
  $PSQL -f "$DIR/fn.sql"
}

$PSQL <<'SQL'
CREATE ROLE anon NOLOGIN;  CREATE ROLE authenticated NOLOGIN;  CREATE ROLE service_role NOLOGIN;
CREATE SCHEMA auth;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT NULL::uuid $$;
CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$ SELECT NULL::text $$;
CREATE FUNCTION public.current_tenant_id() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT '00000000-0000-0000-0000-000000000001'::uuid $$;
CREATE FUNCTION public.is_global_admin() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT false $$;
CREATE FUNCTION public.is_restoring() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT COALESCE(current_setting('app.restoring', true), '') = 'on' $$;
CREATE TABLE processed_ops (fn text, op_id text, tenant_id uuid, claimed_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY (fn, op_id));
CREATE TABLE clients (id text PRIMARY KEY, tenant_id uuid, name text, outstanding_balance numeric DEFAULT 0, deleted_at timestamptz);
CREATE TABLE sales (id text PRIMARY KEY, tenant_id uuid, "shopId" text, "customerInfo" jsonb, items jsonb, "totalAmount" numeric,
  "paidAmount" numeric, "paymentStatus" text, status text, "paymentMethod" text, "lastPaymentDate" text, date text, receipt_paid numeric NOT NULL DEFAULT 0,
  location_id uuid, "bookedBy" text, void_reason text, voided_at timestamptz, deleted_at timestamptz, created_at timestamptz DEFAULT now());
CREATE TABLE invoices (id text PRIMARY KEY, tenant_id uuid, sale_id text, paid_amount numeric, payment_status text, status text, deleted_at timestamptz);
CREATE TABLE client_payments (id text PRIMARY KEY, tenant_id uuid, client_id text REFERENCES clients(id), amount numeric, date text, payment_method text,
  notes text, recorded_by text, allocated_to jsonb, for_sale_id text, for_bills text[], deleted_at timestamptz, created_at timestamptz DEFAULT now());
CREATE TABLE accounts (id text PRIMARY KEY, tenant_id uuid, type text, is_default boolean, linked_bank_account_id text, deleted_at timestamptz, created_at timestamptz DEFAULT now());
CREATE TABLE account_transactions (id text PRIMARY KEY, tenant_id uuid, account_id text, date date, direction text, amount numeric, mode text,
  ref_type text, ref_id text, note text, location_id uuid, created_at timestamptz DEFAULT now());
CREATE TABLE sales_returns (id text PRIMARY KEY, tenant_id uuid, sale_id text, client_id text, items jsonb, total_amount numeric, deleted_at timestamptz);
CREATE TABLE sales_return_items (return_id text, tenant_id uuid, product_id text, quantity numeric, deleted_at timestamptz);
CREATE TABLE sale_items (sale_id text, product_id text, product_name text, quantity numeric, line_no int, deleted_at timestamptz);
CREATE TABLE sale_batch_consumption (sale_id text, batch_id uuid, qty_taken numeric);
CREATE TABLE product_batches (id uuid, qty_remaining numeric, updated_at timestamptz);
CREATE TABLE inventory_locations (id uuid, tenant_id uuid, type text, created_at timestamptz);
CREATE TABLE inventory_balances (location_id uuid, product_id text, tenant_id uuid, quantity numeric, updated_at timestamptz);
CREATE TABLE movement_log (id text, date text, product_id text, product_name text, type text, quantity numeric, reason text, user_id text, tenant_id uuid);
CREATE TABLE appointments (sale_id text, status text, tenant_id uuid);
SQL
R=20270132_collections_are_receipts.sql
fn _client_balance $R
fn _recalc_outstanding_for_client 20270102_return_credit_in_client_balance.sql
fn _fifo_replay_client_payments $R
fn _trg_payments_recalc_outstanding $R
fn _trg_sales_recalc_outstanding $R
fn post_sale_to_ledger $R
fn post_client_payment_to_ledger 20270109_ledger_accounts_provisioned_once.sql
fn settle_sale_payment $R
fn void_sale 20270161_void_restores_only_unreturned.sql
$PSQL <<'SQL'
-- 20270141's one line, so the body is production's
DO $$ DECLARE d text := pg_get_functiondef('public.settle_sale_payment'::regproc); BEGIN
  EXECUTE replace(d, 'IF p_tenant_id <> public.current_tenant_id() AND', 'IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND'); END $$;
REVOKE ALL ON FUNCTION public.settle_sale_payment(text, numeric, uuid, text, date, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_sale_payment(text, numeric, uuid, text, date, text) TO authenticated, service_role;
CREATE TRIGGER s1 AFTER INSERT OR UPDATE OR DELETE ON sales FOR EACH ROW EXECUTE FUNCTION _trg_sales_recalc_outstanding();
CREATE TRIGGER s2 AFTER INSERT OR UPDATE ON sales FOR EACH ROW EXECUTE FUNCTION post_sale_to_ledger();
CREATE TRIGGER p1 AFTER INSERT OR UPDATE OR DELETE ON client_payments FOR EACH ROW EXECUTE FUNCTION _trg_payments_recalc_outstanding();
CREATE TRIGGER p2 AFTER INSERT OR UPDATE ON client_payments FOR EACH ROW EXECUTE FUNCTION post_client_payment_to_ledger();

-- ── a made-up shop ──
CREATE FUNCTION t() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-000000000001'::uuid $$;
INSERT INTO accounts (id, tenant_id, type, is_default) VALUES ('A-CASH', t(), 'CASH', true), ('A-UPI', t(), 'UPI', false), ('A-BANK', t(), 'BANK', false);
INSERT INTO clients (id, tenant_id, name) VALUES ('C1', t(), 'Client');
CREATE PROCEDURE bill(p_id text, p_client text, p_method text, p_paid numeric) LANGUAGE sql AS $$
  INSERT INTO sales (id, tenant_id, "shopId", items, "totalAmount", "paidAmount", "paymentStatus", status, "paymentMethod", date)
  VALUES (p_id, t(), p_client, '[]', 100, p_paid, CASE WHEN p_paid > 0 THEN 'PARTIAL' ELSE 'UNPAID' END, 'COMPLETED', p_method, '2026-12-01');
  INSERT INTO invoices (id, tenant_id, sale_id, paid_amount, payment_status, status) VALUES ('INV-' || p_id, t(), p_id, p_paid, 'UNPAID', 'DRAFT');
$$;
-- P*: paid in full. O*: owes. A client's cash, UPI and credit bill, and a walk-in's
DO $$ BEGIN
  CALL bill('Pcash', 'C1', 'CASH', 0);  CALL bill('Pupi', 'C1', 'UPI', 0);
  CALL bill('Pcredit', 'C1', 'CREDIT', 0);  CALL bill('Pwalkin', NULL, 'CASH', 10);
  PERFORM settle_sale_payment(id, 100, t(), 'CASH', '2026-12-02', 'first-' || id) FROM sales WHERE id LIKE 'P%';
  CALL bill('Ocash', 'C1', 'CASH', 30);  CALL bill('Oupi', 'C1', 'UPI', 0);
  CALL bill('Owalkin', NULL, 'CASH', 10.5);
END $$;
-- a cash sale of before the receipts: PAID by its status, no figure on it
CALL bill('Plegacy', 'C1', 'CASH', 0);
UPDATE sales SET "paymentStatus" = 'PAID', "paidAmount" = NULL WHERE id = 'Plegacy';
-- given away: nothing was ever owed
CALL bill('Pfree', NULL, 'CASH', 0);
UPDATE sales SET "totalAmount" = 0 WHERE id = 'Pfree';

-- everything the function can write, without the made-up ids
CREATE FUNCTION state() RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(E'\n',
    (SELECT string_agg(concat_ws(' ', id, "paidAmount", "paymentStatus", status, receipt_paid, "lastPaymentDate", voided_at IS NOT NULL, deleted_at IS NOT NULL), E'\n' ORDER BY id) FROM sales),
    (SELECT string_agg(concat_ws(' ', id, paid_amount, payment_status, status), E'\n' ORDER BY id) FROM invoices),
    (SELECT string_agg(concat_ws(' ', id, amount, payment_method, allocated_to, for_sale_id), E'\n' ORDER BY id) FROM client_payments),
    (SELECT string_agg(concat_ws(' ', account_id, date, direction, amount, mode, ref_type, ref_id, note), E'\n' ORDER BY ref_type, ref_id, amount) FROM account_transactions),
    (SELECT string_agg(concat_ws(' ', id, outstanding_balance), E'\n' ORDER BY id) FROM clients),
    (SELECT string_agg(fn || ' ' || op_id, E'\n' ORDER BY op_id) FROM processed_ops)) $$;
SQL

OWES="BEGIN;
SELECT settle_sale_payment('Ocash', 50, t(), 'UPI', '2026-12-05', 'op1');
SELECT settle_sale_payment('Ocash', 50, t(), 'UPI', '2026-12-05', 'op1');
SELECT settle_sale_payment('Oupi', 500, t(), NULL, '2026-12-05', 'op2');
SELECT settle_sale_payment('Oupi', 500, t(), NULL, '2026-12-05', 'op2');
SELECT settle_sale_payment('Owalkin', 25.25, t(), 'CASH', '2026-12-06', 'op4');
SELECT settle_sale_payment('Owalkin', 25.25, t(), 'CASH', '2026-12-06', 'op4');
SELECT settle_sale_payment('Owalkin', 900, t(), 'CASH', '2026-12-06', 'op5');
SELECT settle_sale_payment('Owalkin', 900, t(), 'CASH', '2026-12-06', 'op5');
SELECT settle_sale_payment(id, 100, t(), 'CASH', '2026-12-02', 'first-' || id) FROM sales WHERE id IN ('Pcash', 'Pupi', 'Pcredit', 'Pwalkin') ORDER BY id;
SELECT state(); ROLLBACK;"
META="SELECT oid, pg_get_function_identity_arguments(oid), provolatile, prosecdef, proconfig, proacl, proowner FROM pg_proc WHERE proname = 'settle_sale_payment'"
BODY="SELECT md5(prosrc) FROM pg_proc WHERE proname = 'settle_sale_payment'"

[ "$($PSQL -c "$BODY")" = 4568aea7b8dddd7ddde805e46d2dda2d ] || die "this is not production's body"
M="$MIG/20270259_bill_already_paid.sql";  U="$HERE/bill_already_paid_undo.sql"
$PSQL -1 -f "$M" > "$DIR/early" 2>&1 && die "5. it ran without 20270240"
grep -q 'apply 20270237 and 20270240 first' "$DIR/early" || die "5. $(cat "$DIR/early")"
$PSQL -f "$HERE/bill_already_paid_body.sql"
[ "$($PSQL -c "$BODY")" = 0ab00c49d4f0f16022e273a5876e80a1 ] || die "this is not the body 20270240 leaves"
$PSQL -c "$OWES" > "$DIR/owes.before";  $PSQL -c "$META" > "$DIR/meta.before"
GOT=$($PSQL <<'SQL'
BEGIN;
SELECT settle_sale_payment(id, 100, t(), 'CASH', '2026-12-05', 'again')->>'recorded' FROM sales WHERE id = 'Pcredit';
SELECT settle_sale_payment('Pwalkin', 100, t(), 'CASH', '2026-12-05', 'again2')->>'recorded';
ROLLBACK;
SQL
)
[ "$GOT" = "$(printf '0\n0.00')" ] || die "1. expected the fault before the migration, got: $GOT"
echo "ok 1  before: 100 more on a paid bill answers success with 0 recorded, a walk-in's too"

$PSQL -1 -f "$M"
[ "$($PSQL -c "$BODY")" = 806d7aa729770e2b711e79a36ef37ca7 ] || die "5. not the body tested"
$PSQL -1 -f "$M" 2>&1 | grep -q 'already has it' || die "5. the second run"
$PSQL -c "$META" | cmp -s - "$DIR/meta.before" || die "5. signature, settings or grants moved"

$PSQL <<'SQL'
DO $$
DECLARE b text; op text; before text := state(); code text; hint text; n int := 0;
BEGIN
  FOR b IN SELECT id FROM sales WHERE id LIKE 'P%' LOOP
    FOREACH op IN ARRAY ARRAY[NULL, 'new-op'] LOOP
      BEGIN
        PERFORM settle_sale_payment(b, 20, t(), 'CASH', '2026-12-05', op);
        RAISE EXCEPTION 'FAIL 2. % was accepted', b;
      EXCEPTION WHEN invalid_parameter_value THEN
        GET STACKED DIAGNOSTICS code = RETURNED_SQLSTATE, hint = PG_EXCEPTION_HINT;
        IF hint IS DISTINCT FROM 'BILL_ALREADY_PAID' OR SQLERRM <> 'Bill ' || b || ' is already paid in full, so this payment was not recorded.' THEN
          RAISE EXCEPTION 'FAIL 2. % % % %', b, code, hint, SQLERRM;
        END IF;
        n := n + 1;
      END;
    END LOOP;
  END LOOP;
  IF n <> 12 OR state() <> before THEN RAISE EXCEPTION 'FAIL 2. % tries, or something was written', n; END IF;
END $$;
-- a voided or deleted bill that was paid is still said to be that (20270240)
BEGIN;
DO $$
DECLARE hint text;
BEGIN
  UPDATE sales SET voided_at = now() WHERE id = 'Pwalkin';
  BEGIN
    PERFORM settle_sale_payment('Pwalkin', 20, t());
    RAISE EXCEPTION 'FAIL 2. voided and paid was accepted';
  EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_HINT;
    IF hint <> 'BILL_VOIDED' THEN RAISE EXCEPTION 'FAIL 2. voided and paid: % %', hint, SQLERRM; END IF;
  END;
  UPDATE sales SET deleted_at = now() WHERE id = 'Pwalkin';
  BEGIN
    PERFORM settle_sale_payment('Pwalkin', 20, t());
    RAISE EXCEPTION 'FAIL 2. deleted and paid was accepted';
  EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_HINT;
    IF hint <> 'BILL_DELETED' THEN RAISE EXCEPTION 'FAIL 2. deleted and paid: % %', hint, SQLERRM; END IF;
  END;
END $$;
ROLLBACK;
SQL
echo "ok 2  after: 12 tries on bills that owe nothing refused, BILL_ALREADY_PAID, nothing written, op id free"

$PSQL -c "$OWES" > "$DIR/owes.after"
cmp "$DIR/owes.before" "$DIR/owes.after" || die "3. an answer or a row changed"
[ "$(grep -c '"duplicate": true' "$DIR/owes.after")" = 8 ] || die "3. a resend was not answered as a duplicate"
echo "ok 3  bills that owe: same answers, same rows; 8 resends, 4 of them of the payment that paid the bill, still duplicates"

# race FIRST SECOND: FIRST holds the row for 1.5 s; SECOND starts while it does
race() {
  $PSQL -c "BEGIN; $1; SELECT pg_sleep(1.5); COMMIT;" > "$DIR/a" 2>&1 & A=$!
  sleep 0.6
  $PSQL -c "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'PgSleep'" | grep -qx 1 || die "4. the first connection is not holding the row"
  $PSQL -c "$2" > "$DIR/b" 2>&1 || true
  wait "$A" || die "4. $(cat "$DIR/a")"
}
$PSQL -c "CALL bill('R1', 'C1', 'CASH', 0)" -c "CALL bill('R2', NULL, 'CASH', 0)" -c "CALL bill('R3', NULL, 'CASH', 0)" -c "CALL bill('R4', NULL, 'CASH', 0)"
race "SELECT settle_sale_payment('R1', 100, t(), 'CASH', '2026-12-05', 'r1a')" "SELECT settle_sale_payment('R1', 100, t(), 'CASH', '2026-12-05', 'r1b')"
grep -q BILL_ALREADY_PAID "$DIR/b" || die "4. client bill: $(cat "$DIR/b")"
race "SELECT settle_sale_payment('R2', 100, t(), 'CASH', '2026-12-05', 'r2a')" "SELECT settle_sale_payment('R2', 100, t(), 'CASH', '2026-12-05', 'r2b')"
grep -q BILL_ALREADY_PAID "$DIR/b" || die "4. walk-in bill: $(cat "$DIR/b")"
race "SELECT settle_sale_payment('R3', 100, t(), 'CASH', '2026-12-05', 'r3')" "SELECT settle_sale_payment('R3', 100, t(), 'CASH', '2026-12-05', 'r3')"
grep -q '"duplicate": true' "$DIR/b" || die "4. same press twice: $(cat "$DIR/b")"
race "SELECT settle_sale_payment('R4', 70, t(), 'CASH', '2026-12-05', 'r4a')" "SELECT settle_sale_payment('R4', 70, t(), 'CASH', '2026-12-05', 'r4b')"
grep -q '"recorded": 30' "$DIR/b" || die "4. the last 30: $(cat "$DIR/b")"
GOT=$($PSQL -c "SELECT id, \"paidAmount\", (SELECT sum(amount) FROM account_transactions a WHERE a.ref_id = s.id OR a.ref_id IN (SELECT p.id FROM client_payments p WHERE p.for_sale_id = s.id)) FROM sales s WHERE id LIKE 'R%' ORDER BY id")
[ "$GOT" = "$(printf 'R1|100.00|100.00\nR2|100.00|100.00\nR3|100.00|100.00\nR4|100.00|100.00')" ] || die "4. $GOT"
echo "ok 4  two connections: the second full payment refused, the same press twice is one, 70 and 70 on 100 record 70 and 30"

$PSQL -1 -f "$U"
[ "$($PSQL -c "$BODY")" = 0ab00c49d4f0f16022e273a5876e80a1 ] || die "5. undo"
$PSQL -1 -f "$U" 2>&1 | grep -q 'already undone' || die "5. the second undo"
# with the line 20270210 puts at the top of the body
$PSQL <<'SQL'
DO $$ BEGIN
  EXECUTE regexp_replace(pg_get_functiondef('settle_sale_payment'::regproc), E'\nBEGIN\n',
    E'\nBEGIN\n  IF COALESCE(current_setting(''app.plan_lock_open'', true), '''') <> ''on'' THEN PERFORM 1; END IF;\n');
END $$;
SQL
W=$($PSQL -c "$BODY");  [ "$W" != 0ab00c49d4f0f16022e273a5876e80a1 ] || die "5. the line of 20270210 is not in"
$PSQL -1 -f "$M";  [ "$($PSQL -c "$BODY")" != "$W" ] || die "5. not in on top of 20270210"
$PSQL -1 -f "$U";  [ "$($PSQL -c "$BODY")" = "$W" ] || die "5. undo on top of 20270210"
$PSQL -c "$META" | cmp -s - "$DIR/meta.before" || die "5. the settings moved"
echo "ok 5  needs 20270240; with and without the line of 20270210; one version, same settings and grants, run twice, undone"
echo "ALL OK"
