#!/bin/sh
# settle_sale_payment and a voided or deleted bill (20270257), on a throwaway
# local Postgres 17, never on Supabase. The functions and triggers that move the
# money are the recorded ones, read out of their migrations; the tables hold only
# the columns those touch.
#
#   1. before 20270257 a voided bill takes the money (the fault)
#   2. after it: refused, and nothing at all is written
#   3. live bills: the same answers and the same rows before and after
#   4. two connections: a void or a delete that is under way wins; a payment
#      that is under way is kept, and the void waits for it
#   5. one version, same settings and grants; a second run changes nothing; the
#      undo puts the old body back
#
#   supabase/tests/bill_payment_refuses_voided_local.sh
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54357).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PG_TEST_PORT:-54357}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG="$HERE/../migrations"
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17 at $BIN" >&2; exit 2; }
DIR=$(mktemp -d "${TMPDIR:-/tmp}/billpay.XXXXXX")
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
CREATE TABLE processed_ops (fn text, op_id text, tenant_id uuid, PRIMARY KEY (fn, op_id));
CREATE TABLE clients (id text PRIMARY KEY, tenant_id uuid, name text, outstanding_balance numeric DEFAULT 0, deleted_at timestamptz);
CREATE TABLE sales (id text PRIMARY KEY, tenant_id uuid, "shopId" text, "customerInfo" jsonb, items jsonb, "totalAmount" numeric,
  "paidAmount" numeric, "paymentStatus" text, status text, "paymentMethod" text, "lastPaymentDate" text, date text, receipt_paid numeric NOT NULL DEFAULT 0,
  location_id uuid, "bookedBy" text, void_reason text, voided_at timestamptz, deleted_at timestamptz, created_at timestamptz DEFAULT now());
CREATE TABLE invoices (id text PRIMARY KEY, tenant_id uuid, sale_id text, paid_amount numeric, payment_status text, status text, deleted_at timestamptz);
CREATE TABLE client_payments (id text PRIMARY KEY, tenant_id uuid, client_id text REFERENCES clients(id), amount numeric, date text, payment_method text,
  notes text, recorded_by text, allocated_to jsonb, for_sale_id text, for_bills text[], deleted_at timestamptz, created_at timestamptz DEFAULT now());
CREATE TABLE accounts (id text PRIMARY KEY, tenant_id uuid, type text, is_default boolean, linked_bank_account_id text, deleted_at timestamptz, created_at timestamptz DEFAULT now());
CREATE TABLE account_transactions (id text PRIMARY KEY, tenant_id uuid, account_id text, date date, direction text, amount numeric, mode text,
  ref_type text, ref_id text, note text, location_id uuid);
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
-- live L*, voided V*, deleted D*: a client's cash, UPI and credit bill, and a walk-in's
DO $$ DECLARE k text; BEGIN
  FOREACH k IN ARRAY ARRAY['L', 'V', 'D'] LOOP
    CALL bill(k || 'cash', 'C1', 'CASH', 30);  CALL bill(k || 'upi', 'C1', 'UPI', 0);
    CALL bill(k || 'credit', 'C1', 'CREDIT', 0);  CALL bill(k || 'walkin', NULL, 'CASH', 10);
    CALL bill(k || 'paidfirst', 'C1', 'CASH', 0);
    PERFORM settle_sale_payment(k || 'paidfirst', 40, t(), 'CASH', '2026-12-02', 'first-' || k);
  END LOOP;
  PERFORM void_sale(id, 'test') FROM sales WHERE id LIKE 'V%';
  UPDATE sales SET deleted_at = now() WHERE id LIKE 'D%';
END $$;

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

LIVE="BEGIN;
SELECT settle_sale_payment('Lcash', 50, t(), 'UPI', '2026-12-05', 'op1');
SELECT settle_sale_payment('Lcash', 50, t(), 'UPI', '2026-12-05', 'op1');
SELECT settle_sale_payment('Lupi', 500, t(), NULL, '2026-12-05', 'op2');
SELECT settle_sale_payment('Lcredit', 60, t(), 'BANK', '2026-12-06', 'op3');
SELECT settle_sale_payment('Lwalkin', 25, t(), 'CASH', '2026-12-06', 'op4');
SELECT settle_sale_payment('Lwalkin', 25, t(), 'CASH', '2026-12-06', 'op4');
SELECT settle_sale_payment('Lwalkin', 900, t(), 'CASH', '2026-12-06', 'op5');
SELECT settle_sale_payment('Vpaidfirst', 40, t(), 'CASH', '2026-12-02', 'first-V');
SELECT settle_sale_payment('Dpaidfirst', 40, t(), 'CASH', '2026-12-02', 'first-D');
SELECT state(); ROLLBACK;"
META="SELECT oid, pg_get_function_identity_arguments(oid), provolatile, prosecdef, proconfig, proacl, proowner FROM pg_proc WHERE proname = 'settle_sale_payment'"
BODY="SELECT md5(prosrc) FROM pg_proc WHERE proname = 'settle_sale_payment'"

[ "$($PSQL -c "$BODY")" = 4568aea7b8dddd7ddde805e46d2dda2d ] || die "this is not production's body"
$PSQL -c "$LIVE" > "$DIR/live.before";  $PSQL -c "$META" > "$DIR/meta.before"
GOT=$($PSQL <<'SQL'
BEGIN;
SELECT settle_sale_payment('Vcash', 20, t(), 'CASH', '2026-12-05')->>'status';
SELECT count(*) FROM account_transactions WHERE ref_id = 'Vcash' AND note = 'Collection on sale';
ROLLBACK;
SQL
)
[ "$GOT" = "$(printf 'PARTIAL\n1')" ] || die "1. expected the fault before the migration, got: $GOT"
echo "ok 1  before: a voided bill turned PARTIAL and the cash book got the money"

M="$MIG/20270257_bill_payment_refuses_voided.sql"
$PSQL -1 -f "$M";  $PSQL -1 -f "$M" 2>/dev/null
$PSQL -c "$META" | cmp -s - "$DIR/meta.before" || die "5. signature, settings or grants moved"

$PSQL <<'SQL'
DO $$
DECLARE b text; op text; before text := state(); code text; hint text; n int := 0;
BEGIN
  FOREACH b IN ARRAY ARRAY['Vcash', 'Vupi', 'Vcredit', 'Vwalkin', 'Vpaidfirst', 'Dcash', 'Dupi', 'Dcredit', 'Dwalkin', 'Dpaidfirst'] LOOP
    FOREACH op IN ARRAY ARRAY[NULL, 'new-op'] LOOP
      BEGIN
        PERFORM settle_sale_payment(b, 20, t(), 'CASH', '2026-12-05', op);
        RAISE EXCEPTION 'FAIL 2. % was accepted', b;
      EXCEPTION WHEN invalid_parameter_value THEN
        GET STACKED DIAGNOSTICS code = RETURNED_SQLSTATE, hint = PG_EXCEPTION_HINT;
        IF code <> '22023' OR hint <> 'BILL_NOT_LIVE' OR SQLERRM <> 'Bill ' || b || ' was voided or deleted, so a payment cannot be recorded on it.' THEN
          RAISE EXCEPTION 'FAIL 2. % % % %', b, code, hint, SQLERRM;
        END IF;
        n := n + 1;
      END;
    END LOOP;
  END LOOP;
  IF n <> 20 OR state() <> before THEN RAISE EXCEPTION 'FAIL 2. something was written'; END IF;
END $$;
SQL
echo "ok 2  after: 20 tries on voided and deleted bills refused, BILL_NOT_LIVE, nothing written, op id free"
$PSQL -c "$LIVE" | cmp - "$DIR/live.before" || die "3. a live bill or a resend is answered or written differently"
echo "ok 3  live bills, and resends of payments made before the void: same answers and rows"

# race FIRST SECOND: FIRST holds the row for 1.5 s; SECOND starts while it does
race() {
  $PSQL -c "BEGIN; $1; SELECT pg_sleep(1.5); COMMIT;" > "$DIR/a" 2>&1 & A=$!
  sleep 0.6
  $PSQL -c "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'PgSleep'" | grep -qx 1 || die "4. the first connection is not holding the row"
  $PSQL -c "$2" > "$DIR/b" 2>&1 || true
  wait "$A" || die "4. $(cat "$DIR/a")"
}
$PSQL -c "CALL bill('R1', 'C1', 'CASH', 0)" -c "CALL bill('R2', NULL, 'CASH', 0)" -c "CALL bill('R3', NULL, 'CASH', 0)"
race "SELECT void_sale('R1')" "SELECT settle_sale_payment('R1', 20, t(), 'CASH', '2026-12-05', 'r1')"
grep -q 'BILL_NOT_LIVE' "$DIR/b" || die "4. void under way: $(cat "$DIR/b")"
race "UPDATE sales SET deleted_at = now() WHERE id = 'R2'" "SELECT settle_sale_payment('R2', 20, t(), 'CASH', '2026-12-05', 'r2')"
grep -q 'BILL_NOT_LIVE' "$DIR/b" || die "4. delete under way: $(cat "$DIR/b")"
race "SELECT settle_sale_payment('R3', 20, t(), 'CASH', '2026-12-05', 'r3')" "SELECT void_sale('R3')"
GOT=$($PSQL -c "SELECT id, \"paidAmount\", \"paymentStatus\", (SELECT count(*) FROM account_transactions WHERE ref_id = s.id) FROM sales s WHERE id LIKE 'R%' ORDER BY id")
[ "$GOT" = "$(printf 'R1|0|VOIDED|0\nR2|0|UNPAID|0\nR3|20.00|VOIDED|1')" ] || die "4. $GOT"
echo "ok 4  two connections: a void or delete under way wins; a payment under way is kept and the void follows"

$PSQL -1 -f "$HERE/bill_payment_refuses_voided_undo.sql"
[ "$($PSQL -c "$BODY")" = 4568aea7b8dddd7ddde805e46d2dda2d ] || die "5. undo"
$PSQL -c "$META" | cmp -s - "$DIR/meta.before" || die "5. undo moved the settings"
echo "ok 5  one version, same settings and grants, run twice, undone"
echo "ALL OK"
