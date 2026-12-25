#!/bin/sh
# Supplier payments and "You owe" when two suppliers share a name (20270258), on
# a throwaway local Postgres 17, never on Supabase. The functions are the
# recorded production ones (supabase/reference/prod-functions); the tables hold
# only the columns those touch.
#
#   1. before 20270258: another supplier's bill takes the payment, and the
#      namesake's bill is owed twice (the faults)
#   2. after: refused with its reason, and nothing at all is written
#   3. a supplier's own bills, on-account payments, resends and the other
#      refusals: the same answers and rows before and after
#   4. two connections: a change of the bill's supplier that is under way is
#      seen by the payment; a payment under way is kept and the change waits;
#      two payments for one bill take turns
#   5. "You owe" by id, and by name only when one live supplier has it; a shop
#      with no shared name: the same answer before and after
#   6. one version each, same settings and grants; run twice; undone
#
#   supabase/tests/supplier_payment_own_bill_local.sh
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54358).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PG_TEST_PORT:-54358}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG="$HERE/../migrations"
REF="$HERE/../reference/prod-functions"
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17 at $BIN" >&2; exit 2; }
DIR=$(mktemp -d "${TMPDIR:-/tmp}/suppay.XXXXXX")
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale=C >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w \
  -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off -c TimeZone=UTC" start >/dev/null
PSQL="$BIN/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d postgres"
die() { echo "FAIL $*" >&2; exit 1; }

$PSQL <<'SQL'
CREATE ROLE anon NOLOGIN;  CREATE ROLE authenticated NOLOGIN;  CREATE ROLE service_role NOLOGIN;
CREATE FUNCTION t() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-000000000001'::uuid $$;
CREATE FUNCTION current_tenant_id() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT t() $$;
CREATE FUNCTION is_global_admin() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT false $$;
CREATE FUNCTION is_restoring() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT COALESCE(current_setting('app.restoring', true), '') = 'on' $$;
CREATE TABLE suppliers (id text PRIMARY KEY, tenant_id uuid, name text, balance numeric DEFAULT 0, deleted_at timestamptz, updated_at timestamptz);
CREATE TABLE purchases (id text PRIMARY KEY, tenant_id uuid, bill_id text, supplier_id text, supplier_name text, date text, payment_type text,
  total_amount numeric, paid_amount numeric, created_at timestamptz, updated_at timestamptz, deleted_at timestamptz);
CREATE TABLE supplier_payments (id text PRIMARY KEY, tenant_id uuid, supplier_id text, supplier_name text, amount numeric, payment_method text,
  date date, reference_no text, note text, purchase_id text, deleted_at timestamptz);
CREATE TABLE purchase_returns (id text PRIMARY KEY, tenant_id uuid, supplier_id text, supplier_name text, total_amount numeric, deleted_at timestamptz);
CREATE TABLE accounts (id text PRIMARY KEY, tenant_id uuid, type text, is_default boolean, deleted_at timestamptz, created_at timestamptz DEFAULT now(), linked_bank_account_id text);
CREATE TABLE account_transactions (id text PRIMARY KEY, tenant_id uuid, account_id text, date date, direction text, amount numeric, mode text, ref_type text, ref_id text, note text);
SQL
for F in get_supplier_owed settle_purchase_payment post_supplier_payment_to_ledger; do
  { cat "$REF/$F.sql"; echo ';'; } > "$DIR/fn.sql";  $PSQL -f "$DIR/fn.sql"
done
$PSQL <<'SQL'
-- 20270141's one line, so the two bodies are production's
DO $$ DECLARE f text; BEGIN
  FOREACH f IN ARRAY ARRAY['get_supplier_owed', 'settle_purchase_payment'] LOOP
    EXECUTE replace(pg_get_functiondef(('public.' || f)::regproc), 'p_tenant_id <> public.current_tenant_id()', 'NOT COALESCE(p_tenant_id = public.current_tenant_id(), false)');
  END LOOP;
END $$;
REVOKE ALL ON FUNCTION get_supplier_owed(uuid), settle_purchase_payment(text, uuid, text, text, numeric, text, date, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION get_supplier_owed(uuid), settle_purchase_payment(text, uuid, text, text, numeric, text, date, text, text) TO authenticated, service_role;
CREATE TRIGGER trg_supplier_payments_post_ledger AFTER INSERT OR UPDATE ON supplier_payments FOR EACH ROW EXECUTE FUNCTION post_supplier_payment_to_ledger();

-- ── a made-up shop: S1 and S2 share a name, S3 has its own, S4 was deleted and
-- S5 has S4's name ──
INSERT INTO accounts VALUES ('A-CASH', t(), 'CASH', true);
INSERT INTO suppliers (id, tenant_id, name, balance, deleted_at) VALUES
  ('S1', t(), 'Twin', 100, NULL), ('S2', t(), 'Twin', 100, NULL), ('S3', t(), 'Alone', 100, NULL),
  ('S4', t(), 'Left', 100, now()), ('S5', t(), 'Left', 0, NULL), ('S6', t(), '', 0, NULL),
  ('X1', '00000000-0000-0000-0000-000000000002', 'Alone', 0, NULL);
CREATE PROCEDURE bill(p_id text, p_sup text, p_name text, p_total numeric DEFAULT 100) LANGUAGE sql AS $$
  INSERT INTO purchases (id, tenant_id, bill_id, supplier_id, supplier_name, date, payment_type, total_amount, paid_amount, created_at)
  VALUES (p_id, t(), 'B' || p_id, p_sup, p_name, '2026-12-01', 'CREDIT', p_total, 0, '2026-12-01') $$;
CALL bill('P1', 'S1', 'Twin');  CALL bill('P2', 'S2', 'Twin', 70);  CALL bill('P3', 'S3', 'Old name', 50);
CALL bill('P4', 'S4', 'Left', 40);
CALL bill('N-twin', NULL, 'Twin', 30);  CALL bill('N-alone', NULL, 'Alone', 20);  CALL bill('N-empty', '', 'Alone', 15);
CALL bill('N-left', NULL, 'Left', 10);  CALL bill('N-none', NULL, NULL, 5);  CALL bill('N-blank', NULL, '', 6);  CALL bill('N-nobody', NULL, 'Nobody', 7);

CREATE FUNCTION pay(p_id text, p_sup text, p_bill text, p_amount numeric DEFAULT 5) RETURNS text LANGUAGE plpgsql AS $$
DECLARE h text; c text;
BEGIN
  PERFORM settle_purchase_payment(p_id, t(), p_sup, p_bill, p_amount, 'CASH', '2026-12-05');
  RETURN 'paid';
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS h = PG_EXCEPTION_HINT, c = RETURNED_SQLSTATE;
  RETURN concat_ws(' ', c, h, SQLERRM);
END $$;
CREATE FUNCTION state() RETURNS text LANGUAGE sql AS $$
  SELECT concat_ws(E'\n',
    (SELECT string_agg(concat_ws(' ', id, supplier_id, paid_amount), E'\n' ORDER BY id) FROM purchases),
    (SELECT string_agg(concat_ws(' ', id, balance), E'\n' ORDER BY id) FROM suppliers),
    (SELECT string_agg(concat_ws(' ', id, supplier_id, supplier_name, amount, purchase_id), E'\n' ORDER BY id) FROM supplier_payments),
    (SELECT string_agg(concat_ws(' ', account_id, direction, amount, ref_id), E'\n' ORDER BY ref_id) FROM account_transactions)) $$;
SQL

OWN="BEGIN;
SELECT pay('a1', 'S1', 'P1', 60);    SELECT pay('a1', 'S1', 'P1', 5);      SELECT pay('a2', 'S1', 'P1', 60);
SELECT pay('a3', 'S2', 'P2', 70);    SELECT pay('a4', 'S3', 'P3', 10);     SELECT pay('a5', 'S4', 'P4', 10);
SELECT pay('a6', 'S3', 'N-alone');   SELECT pay('a7', 'S3', 'N-empty');    SELECT pay('a8', 'S5', 'N-left');
SELECT pay('a9', 'S2', NULL, 25);    SELECT pay('b1', 'S1', 'missing');    SELECT pay('b2', 'S1', 'P1', 0);
SELECT state(); ROLLBACK;"
BODY="SELECT string_agg(md5(prosrc), ' ' ORDER BY proname) FROM pg_proc WHERE proname IN ('get_supplier_owed', 'settle_purchase_payment')"
META="SELECT oid, proname, pg_get_function_identity_arguments(oid), pg_get_expr(proargdefaults, 0), provolatile, prosecdef, proconfig, proacl, proowner FROM pg_proc WHERE proname IN ('get_supplier_owed', 'settle_purchase_payment') ORDER BY proname"
# "You owe": each supplier and its sum, then the total
OWE="SELECT coalesce(string_agg(o->>'id' || '=' || (o->>'owed'), ' ' ORDER BY o->>'id'), '') || ' total=' || max(j->>'total') || ' advance=' || max(j->>'advance') FROM (SELECT get_supplier_owed(t()) j) q LEFT JOIN LATERAL jsonb_array_elements(j->'owing') o ON true"
PRODUCTION="6100057e4c930381004900baaffb8c1c bc054ec9f6a3f0c75a033aab2bf3e4f5"

[ "$($PSQL -c "$BODY")" = "$PRODUCTION" ] || die "these are not production's bodies"
$PSQL -c "$OWN" > "$DIR/own.before";  $PSQL -c "$META" > "$DIR/meta.before"
[ "$(grep -c '^paid$' "$DIR/own.before")" = 8 ] || die "3. $(cat "$DIR/own.before")"
GOT=$($PSQL -c "BEGIN" -c "SELECT pay('x', 'S2', 'P1', 60)" -c "SELECT balance FROM suppliers WHERE id = 'S2'" -c "ROLLBACK")
[ "$GOT" = "$(printf 'paid\n40')" ] || die "1. expected the fault before the migration, got: $GOT"
$PSQL -c "$OWE" > "$DIR/owe.before"
grep -q '^S1=200 S2=200 ' "$DIR/owe.before" || die "1. expected the twins to owe each other's bills, got: $(cat "$DIR/owe.before")"
echo "ok 1  before: the wrong supplier's balance came down; each twin was owed both bills"

# a shop where no two suppliers, deleted ones included, share a name
UNSHARED="BEGIN;
UPDATE suppliers SET name = 'Name ' || id;  UPDATE purchases p SET supplier_name = COALESCE((SELECT name FROM suppliers WHERE id = p.supplier_id), 'Name S3');
INSERT INTO supplier_payments (id, tenant_id, supplier_id, supplier_name, amount, purchase_id) VALUES ('u1', t(), 'S1', 'Name S1', 12, NULL), ('u2', t(), NULL, 'Name S3', 13, NULL), ('u3', t(), 'S2', 'Name S2', 14, 'P2'), ('u4', t(), 'S5', 'Name S5', 90, NULL);
UPDATE purchases SET paid_amount = 20 WHERE id = 'P2';
INSERT INTO purchase_returns (id, tenant_id, supplier_id, supplier_name, total_amount) VALUES ('r1', t(), 'S1', 'Name S1', 3), ('r2', t(), '', 'Name S3', 4);
SELECT get_supplier_owed(t()); ROLLBACK;"
$PSQL -c "$UNSHARED" > "$DIR/unshared.before"

M="$MIG/20270258_supplier_payment_own_bill.sql"
$PSQL -1 -f "$M";  $PSQL -1 -f "$M" 2>/dev/null
[ "$($PSQL -c "$BODY")" != "$PRODUCTION" ] || die "6. nothing changed"
$PSQL -c "$META" | cmp -s - "$DIR/meta.before" || die "6. signature, settings or grants moved"

$PSQL <<'SQL'
DO $$
DECLARE c record; got text; before text := state();
BEGIN
  FOR c IN SELECT * FROM (VALUES
    ('S2', 'P1', 'BILL_OTHER_SUPPLIER'), ('S1', 'P2', 'BILL_OTHER_SUPPLIER'), ('S3', 'P1', 'BILL_OTHER_SUPPLIER'), ('S5', 'P4', 'BILL_OTHER_SUPPLIER'),
    ('S1', 'N-alone', 'BILL_OTHER_SUPPLIER'), ('S4', 'N-left', 'BILL_OTHER_SUPPLIER'), ('X1', 'N-alone', 'BILL_OTHER_SUPPLIER'),
    ('missing', 'P1', 'BILL_OTHER_SUPPLIER'), (NULL, 'P1', 'BILL_OTHER_SUPPLIER'),
    ('S1', 'N-twin', 'BILL_SUPPLIER_UNKNOWN'), ('S2', 'N-twin', 'BILL_SUPPLIER_UNKNOWN'), ('S1', 'N-none', 'BILL_SUPPLIER_UNKNOWN'),
    ('S6', 'N-blank', 'BILL_SUPPLIER_UNKNOWN'), ('S1', 'N-nobody', 'BILL_SUPPLIER_UNKNOWN')) v(sup, bill, hint) LOOP
    got := pay('new', c.sup, c.bill);
    IF got NOT LIKE '22023 ' || c.hint || ' This bill %, so the payment was not recorded. %' THEN RAISE EXCEPTION 'FAIL 2. % on %: %', c.sup, c.bill, got; END IF;
  END LOOP;
  IF state() <> before THEN RAISE EXCEPTION 'FAIL 2. something was written'; END IF;
END $$;
-- one that is wrong in two ways names the supplier, not the sum
DO $$ BEGIN IF pay('new', 'S2', 'P1', 5000) NOT LIKE '%BILL_OTHER_SUPPLIER%' THEN RAISE EXCEPTION 'FAIL 2. order'; END IF; END $$;
SQL
echo "ok 2  after: 14 wrong pairs refused with their reason, nothing written"
$PSQL -c "$OWN" | cmp - "$DIR/own.before" || die "3. an own bill, a resend or another refusal is answered or written differently"
# a payment saved before the bill moved to another supplier: a resend is answered as before
GOT=$($PSQL -c "BEGIN" -c "SELECT pay('m1', 'S1', 'P1')" -c "UPDATE purchases SET supplier_id = 'S3' WHERE id = 'P1'" -c "SELECT left(pay('m1', 'S1', 'P1'), 5)" -c "ROLLBACK")
[ "$GOT" = "$(printf 'paid\n23505')" ] || die "3. resend: $GOT"
echo "ok 3  own bills, on-account payments, resends and other refusals: same answers and rows"

# race FIRST SECOND: FIRST holds the row for 1.5 s; SECOND starts while it does
race() {
  $PSQL -c "BEGIN; $1; SELECT pg_sleep(1.5); COMMIT;" > "$DIR/a" 2>&1 & A=$!
  sleep 0.6
  $PSQL -c "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'PgSleep'" | grep -qx 1 || die "4. the first connection is not holding the row"
  $PSQL -c "$2" > "$DIR/b" 2>&1 || true
  wait "$A" || die "4. $(cat "$DIR/a")"
}
$PSQL -c "CALL bill('R1', 'S1', 'Twin')" -c "CALL bill('R2', 'S1', 'Twin')" -c "CALL bill('R3', 'S1', 'Twin')"
race "UPDATE purchases SET supplier_id = 'S2' WHERE id = 'R1'" "SELECT pay('r1', 'S1', 'R1', 20)"
grep -q 'BILL_OTHER_SUPPLIER' "$DIR/b" || die "4. change under way: $(cat "$DIR/b")"
race "SELECT pay('r2', 'S1', 'R2', 20)" "UPDATE purchases SET supplier_id = 'S2' WHERE id = 'R2'"
race "SELECT pay('r3', 'S1', 'R3', 60)" "SELECT pay('r4', 'S1', 'R3', 60)"
grep -q 'more than this bill still owes' "$DIR/b" || die "4. two payments: $(cat "$DIR/b")"
GOT=$($PSQL -c "SELECT p.id, p.supplier_id, p.paid_amount, string_agg(sp.id || ' ' || sp.supplier_id, ',') FROM purchases p LEFT JOIN supplier_payments sp ON sp.purchase_id = p.id WHERE p.id LIKE 'R%' GROUP BY p.id ORDER BY p.id")
[ "$GOT" = "$(printf 'R1|S2|0|\nR2|S2|20|r2 S1\nR3|S1|60|r3 S1')" ] || die "4. $GOT"
echo "ok 4  two connections: a change of supplier under way is seen; a payment under way is kept; two payments take turns"

$PSQL -c "DELETE FROM purchases WHERE id LIKE 'R%'" -c "DELETE FROM supplier_payments"
GOT=$($PSQL -c "$OWE")
[ "$GOT" = "S1=100 S2=70 S3=85 S5=10 total=265 advance=0" ] || die "5. $GOT"
GOT=$($PSQL -c "BEGIN" -c "INSERT INTO supplier_payments (id, tenant_id, supplier_id, supplier_name, amount) VALUES ('q1', t(), 'S1', 'Twin', 30), ('q2', t(), NULL, 'Twin', 9), ('q3', t(), NULL, 'Alone', 5)" \
  -c "INSERT INTO purchase_returns (id, tenant_id, supplier_id, supplier_name, total_amount) VALUES ('q4', t(), 'S2', 'Twin', 80), ('q5', t(), '', 'Alone', 20)" -c "$OWE" -c "ROLLBACK")
[ "$GOT" = "S1=70 S3=60 S5=10 total=140 advance=10" ] || die "5. payments and returns: $GOT"
$PSQL -c "$UNSHARED" | cmp - "$DIR/unshared.before" || die "5. a shop with no shared name got another answer"
echo "ok 5  You owe: each bill, payment and return once, under its own supplier; no shared name, same answer as before"

$PSQL -1 -f "$HERE/supplier_payment_own_bill_undo.sql"
[ "$($PSQL -c "$BODY")" = "$PRODUCTION" ] || die "6. undo"
$PSQL -c "$META" | cmp -s - "$DIR/meta.before" || die "6. undo moved the settings"
$PSQL -1 -f "$M"
echo "ok 6  one version each, same settings and grants, run twice, undone, applied again"
echo "ALL OK"
