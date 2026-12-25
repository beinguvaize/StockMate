#!/bin/sh
# settle_sale_payment while the bill is being voided or deleted on another till
# (20270240), on a throwaway local Postgres 17, never on Supabase. Two connections:
# what no_money_on_dead_bills_test.sql, one transaction, cannot show.
#
#   a. a void under way wins: the payment waits, then is refused (BILL_VOIDED)
#   b. a delete under way wins: the same (BILL_DELETED)
#   c. a payment under way is kept, and the void follows it
#
# Three times: before 20270240 (a. takes the money, the fault), with it, and with it
# and the client locks of 20270237. The functions are the recorded ones and the two
# migrations' own text, read out of their files: only the parts for the functions
# used here, as the other functions are not in this small database.
#
#   supabase/tests/no_money_on_dead_bills_race_local.sh
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54357).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PG_TEST_PORT:-54357}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG="$HERE/../migrations"
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17 at $BIN" >&2; exit 2; }
DIR=$(mktemp -d "${TMPDIR:-/tmp}/deadrace.XXXXXX")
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
SQL

# part FILE FUNCTION...: a migration with only its parts for the functions named,
# and without its checks (they ask for functions that are not here)
part() {
  f="$MIG/$1"; shift
  awk -v names=" $* " '
    /^  IF / { skip = 1 }
    /^  v_def := .*pg_get_functiondef/ { n = $0; sub(/.*public\./, "", n); sub(/\(.*/, "", n); if (index(names, " " n " ") == 0) skip = 2 }
    !skip { print }
    skip == 1 && /^  END IF;/ { skip = 0 }
    skip == 2 && /^  EXECUTE v_def;/ { skip = 0 }' "$f" > "$DIR/part.sql"
  $PSQL -1 -f "$DIR/part.sql"
}

# race FIRST SECOND: FIRST holds the bill for 1.5 s; SECOND starts while it does
race() {
  $PSQL -c "BEGIN; $1; SELECT pg_sleep(1.5); COMMIT;" > "$DIR/a" 2>&1 & A=$!
  sleep 0.6
  $PSQL -c "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'PgSleep'" | grep -qx 1 || die "the first connection is not holding the bill: $(cat "$DIR/a")"
  $PSQL -v VERBOSITY=verbose -c "$2" > "$DIR/b" 2>&1 || true
  wait "$A" || die "$(cat "$DIR/a")"
}
pay() { echo "SELECT settle_sale_payment('$1', 20, t(), 'CASH', '2026-12-05', 'op-$1')"; }
bill() { $PSQL -c "SELECT concat_ws('|', \"paidAmount\", \"paymentStatus\", (SELECT count(*) FROM account_transactions WHERE ref_id = s.id), (SELECT count(*) FROM processed_ops WHERE op_id LIKE '%:op-$1')) FROM sales s WHERE id = '$1'"; }

# the three cases, on new bills named with $1
cases() {
  $PSQL -c "CALL bill('$1a', 'C1', 'CASH', 0)" -c "CALL bill('$1b', NULL, 'CASH', 0)" -c "CALL bill('$1c', NULL, 'CASH', 0)"
  race "SELECT void_sale('$1a')" "$(pay "$1a")"
  grep -q 'BILL_VOIDED' "$DIR/b" || die "$1 a. void under way: $(cat "$DIR/b")"
  race "UPDATE sales SET deleted_at = now() WHERE id = '$1b'" "$(pay "$1b")"
  grep -q 'BILL_DELETED' "$DIR/b" || die "$1 b. delete under way: $(cat "$DIR/b")"
  race "$(pay "$1c")" "SELECT void_sale('$1c')"
  # nothing written and the op id free for a and b; c is kept, then voided
  [ "$(bill "$1a") $(bill "$1b") $(bill "$1c")" = "0|VOIDED|0|0 0|UNPAID|0|0 20.00|VOIDED|1|1" ] || die "$1 $(bill "$1a") $(bill "$1b") $(bill "$1c")"
}

$PSQL -c "CALL bill('old', NULL, 'CASH', 0)"
race "SELECT void_sale('old')" "$(pay old)"
[ "$(bill old)" = "20.00|PARTIAL|1|1" ] || die "before: expected the fault, got $(bill old) $(cat "$DIR/b")"
echo "ok before    a payment that waited for a void was taken on the voided bill"

part 20270240_no_money_on_dead_bills.sql settle_sale_payment
cases x
echo "ok 20270240  a void or delete under way wins, nothing written, op id free; a payment under way is kept and the void follows"

# void_sale reads the bill under its row lock from 20270232 on; 20270237 stands on that line
$PSQL -c "DO \$\$ DECLARE d text := pg_get_functiondef('void_sale'::regproc); l text := E'  SELECT * INTO v_sale FROM public.sales WHERE id = p_id'; BEGIN
  IF position(l || E';\n' IN d) = 0 THEN RAISE EXCEPTION 'void_sale: the line that reads the bill is not there'; END IF;
  EXECUTE replace(d, l || E';\n', l || E' FOR UPDATE;  -- void_sale_row_lock (20270232)\n'); END \$\$"
part 20270237_client_lock_order.sql void_sale settle_sale_payment
[ "$($PSQL -c "SELECT count(*) FROM pg_proc WHERE proname IN ('void_sale', 'settle_sale_payment') AND prosrc LIKE '%_lock_sale_client%'")" = 2 ] || die "20270237 is not in both"
cases y
echo "ok 20270237  the same with the client locks"
echo "ALL OK"
