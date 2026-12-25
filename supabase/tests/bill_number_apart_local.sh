#!/bin/sh
# 20270290 on a throwaway local Postgres 17, never on Supabase: the tables and functions of
# supabase/reference. Every purchase goes through process_purchase with named arguments, as the
# web, the phone and both offline queues send it.
#
#   1. before: two bills of one supplier entered one after the other are one bill
#   2. the migration: no row changed, another body refused, owner and grants kept, run twice
#   3. after: web, phone and a queue sent all at once (items of the two bills mixed): two bills,
#      each whole; the same number with spaces or small letters is one bill; no number on either
#      joins as before; a number on one only does not
#   4. as before: another supplier, date, payment type, shop; more than ten minutes; a deleted row;
#      a row that names its bill; a restore
#   5. Edit bill changes its own bill only; the money and stock of every purchase are the same
#   6. undone exactly
#
#   supabase/tests/bill_number_apart_local.sh     (about 5 seconds)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54365).
set -eu
HERE=$(cd "$(dirname "$0")" && pwd); REF="$HERE/../reference"; MIG="$HERE/../migrations"
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}; PORT=${PG_TEST_PORT:-54365}
DIR=$(mktemp -d "${TMPDIR:-/tmp}/billno.XXXXXX")
trap '"$BIN/pg_ctl" -D "$DIR/data" -m immediate stop >/dev/null 2>&1; rm -rf "$DIR"' EXIT
die() { echo "FAIL $*" >&2; exit 1; }
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/log" -w -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off" start >/dev/null
PSQL="$BIN/psql -X -q -A -t -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres postgres"
. "$HERE/reference.sh"
N="$MIG/20270290_bill_number_apart.sql"; NU="$HERE/bill_number_apart_undo.sql"
$PSQL -c "CREATE ROLE anon" -c "CREATE ROLE authenticated" -c "CREATE ROLE service_role"
python3 -c 'import sys; sys.path.insert(0, sys.argv[1]); sys.dont_write_bytecode = True; import build_schema as b; b.CAPTURED = "/none"; b.main()' "$HERE/../../scripts/rules-db" > "$DIR/schema.sql"
$PSQL -f "$DIR/schema.sql" >/dev/null 2> "$DIR/err" || die "0. $(head -3 "$DIR/err")"
def() { awk -v n="FUNCTION public.$1(" 'index($0, n) && /^CREATE/ { on = 1 } on { print } on && /^\$[a-z]*\$;/ { exit }' "$MIG/$2"; }
{ echo 'SET client_min_messages = warning; SET check_function_bodies = off;'
  ref process_purchase edit_purchase edit_purchase_bill adjust_inventory_atomic recompute_product_cost purchases_assign_bill_id
  def purchase_line_input_gst 20270163_purchase_bill_total_with_gst.sql
  def purchase_line_stock_amount 20270163_purchase_bill_total_with_gst.sql
  def recost_purchase_batches 20260722_recost_refreshes_product_cost.sql
  def resync_purchase_batch 20260722_resync_purchase_batch.sql
  def purchase_line_tax_verdict 20261202_purchase_bill_edit_keeps_tax.sql
} > "$DIR/ref.sql"
$PSQL -f "$DIR/ref.sql" >/dev/null 2> "$DIR/err" || die "0. $(head -3 "$DIR/err")"
$PSQL <<'SQL'
SET client_min_messages = warning;
CREATE FUNCTION t() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000a1'::uuid $$;
CREATE FUNCTION u() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000b1'::uuid $$;
ALTER DATABASE postgres SET request.jwt.claim.sub = '00000000-0000-0000-0000-0000000000b1';
ALTER DATABASE postgres SET request.jwt.claim.role = 'authenticated';
SET session_replication_role = replica;
INSERT INTO users (id, tenant_id, name) VALUES (u(), t(), 'U');
INSERT INTO inventory_locations (id, tenant_id, name, type) VALUES (gen_random_uuid(), t(), 'W', 'WAREHOUSE');
INSERT INTO suppliers (id, tenant_id, name) VALUES ('00000000-0000-0000-0000-000000000051', t(), 'S'), ('00000000-0000-0000-0000-000000000052', t(), 'S2');
INSERT INTO gl_accounts (id, tenant_id, code, name, type, category, normal_balance) SELECT gen_random_uuid(), t(), c, c, 'ASSET', 'x', 'DEBIT' FROM (SELECT DISTINCT (regexp_matches(prosrc, '''([1-6][0-9]{3})''', 'g'))[1] FROM pg_proc WHERE proname LIKE 'gl\_%') x(c);
SET session_replication_role = DEFAULT;
INSERT INTO products (id, tenant_id, name, "costPrice", stock) VALUES ('P', t(), 'P', 0, 0);
-- one item of a bill; its own transaction in each caller below, as the apps send it
CREATE FUNCTION buy(p_id text, no text, p_date text, s int DEFAULT 1, pay text DEFAULT 'CREDIT', amt numeric DEFAULT 50) RETURNS void LANGUAGE sql AS $$
  SELECT process_purchase(p_id => p_id, p_product_id => 'P', p_quantity => 10, p_total_amount => amt, p_supplier_id => '00000000-0000-0000-0000-00000000005' || s,
    p_payment_type => pay, p_date => p_date, p_notes => '', p_user_id => u()::text, p_tenant_id => t(), p_bill_no => no) $$;
-- the bills of one day, each as its items
CREATE FUNCTION bills(d text) RETURNS text LANGUAGE sql AS $$
  SELECT string_agg(b, ' ' ORDER BY b) FROM (SELECT string_agg(id, '+' ORDER BY id) AS b FROM purchases WHERE date = d AND deleted_at IS NULL GROUP BY tenant_id, bill_id) x $$;
CREATE FUNCTION rest(p text) RETURNS text LANGUAGE sql AS $$   -- everything of a purchase but its bill and its times
  SELECT md5(string_agg((to_jsonb(x) - 'id' - 'bill_id' - 'bill_no' - 'date' - 'created_at' - 'updated_at')::text, ',' ORDER BY id)) || (SELECT count(*) FROM product_batches WHERE purchase_id LIKE p || '%') FROM purchases x WHERE id LIKE p || '%' $$;
SQL
q() { $PSQL -c "$1" 2>&1 | grep -v '^$' || true; }
is() { got=$(q "$2"); [ "$got" = "$3" ] || die "$1: got  $got
     want $3"; }
HAS="SELECT tgenabled::text || ' ' || pg_get_triggerdef(oid) FROM pg_trigger WHERE tgfoid = 'purchases_assign_bill_id()'::regprocedure"
q "$HAS" | grep -q 'BEFORE INSERT ON public.purchases' || die "0. the trigger is not there"
two() { for i in $1; do case $i in a*) no=$2;; *) no=$3;; esac; $PSQL -c "SELECT buy('$4$i', $no, '$5')" >/dev/null; done; }
CAT="SELECT md5(string_agg(x, E'\n' ORDER BY x)) FROM (SELECT pg_get_triggerdef(oid) FROM pg_trigger WHERE NOT tgisinternal UNION ALL SELECT pg_get_functiondef(oid) || COALESCE(proacl::text, '') || proowner FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND prokind = 'f') y(x)"
ROWS="SELECT md5(string_agg(p::text, E'\n' ORDER BY id)) FROM purchases p"

two "a1 a2 b1" "'N-1'" "'N-2'" O 2026-12-01
is "1." "SELECT bills('2026-12-01')" 'Oa1+Oa2+Ob1'
echo "ok 1  before: bills N-1 and N-2 of one supplier are one bill: $(q "SELECT bills('2026-12-01')")"

C0=$(q "$CAT"); R0=$(q "$ROWS"); ACL="SELECT COALESCE(proacl::text, '-') || proowner FROM pg_proc WHERE proname = 'purchases_assign_bill_id'"; A0=$(q "$ACL")
{ echo "BEGIN; CREATE OR REPLACE FUNCTION purchases_assign_bill_id() RETURNS trigger LANGUAGE plpgsql AS 'BEGIN RETURN NEW; END';"; cat "$N"; echo 'ROLLBACK;'; } > "$DIR/other.sql"
$PSQL -f "$DIR/other.sql" > "$DIR/err" 2>&1 && die "2. another body was taken"; grep -q 'is not the body this was written for' "$DIR/err" || die "2. $(cat "$DIR/err")"
for i in 1 2; do $PSQL -1 -f "$N" 2> "$DIR/err" || die "2. run $i $(cat "$DIR/err")"; done
is "2. rows" "$ROWS" "$R0"; is "2. grants" "$ACL" "$A0"
is "2. joined before" "SELECT bills('2026-12-01')" 'Oa1+Oa2+Ob1'
echo "ok 2  run twice, no row changed (the bill joined before stays joined), another body refused, owner and grants kept"

two "a1 a2 b1 b2" "'N-1'" "'N-2'" W 2026-12-02
is "3. web, phone" "SELECT bills('2026-12-02')" 'Wa1+Wa2 Wb1+Wb2'
two "a1 b1 a2 b2 a3" "'N-1'" "'N-2'" Q 2026-12-03
is "3. queue, mixed" "SELECT bills('2026-12-03')" 'Qa1+Qa2+Qa3 Qb1+Qb2'
two "a1 b1" "'inv 7'" "' INV 7 '" S 2026-12-04
is "3. spaces, capitals" "SELECT bills('2026-12-04')" 'Sa1+Sb1'
two "a1 b1" NULL "''" E 2026-12-05
is "3. no number" "SELECT bills('2026-12-05')" 'Ea1+Eb1'
two "a1 b1 a2 b2" "'N-1'" NULL H 2026-12-06
is "3. one number" "SELECT bills('2026-12-06')" 'Ha1+Ha2 Hb1+Hb2'
echo "ok 3  two numbers are two bills, also when a queue sends their items mixed; one number is one bill; no number joins as before; a number on one only does not"

D=2026-12-07
$PSQL -c "SELECT buy('K1', 'N', '$D')" -c "SELECT buy('K2', 'N', '$D', 2)" -c "SELECT buy('K3', 'N', '$D', 1, 'CASH')" >/dev/null
is "4. supplier, payment type" "SELECT bills('$D')" 'K1 K2 K3'
D=2026-12-08
$PSQL -c "SELECT buy('L1', 'N', '$D')" -c "UPDATE purchases SET created_at = created_at - interval '11 minutes' WHERE id = 'L1'" -c "SELECT buy('L2', 'N', '$D')" -c "UPDATE purchases SET deleted_at = now() WHERE id = 'L2'" -c "SELECT buy('L3', 'N', '$D')" >/dev/null
is "4. later, deleted" "SELECT string_agg(id || '=' || bill_id, ' ' ORDER BY id) FROM purchases WHERE date = '$D'" 'L1=L1 L2=L2 L3=L3'
D=2026-12-09
$PSQL -c "SELECT buy('M1', 'N', '$D')" -c "INSERT INTO purchases (id, tenant_id, supplier_id, date, payment_type, bill_no, bill_id) VALUES ('M2', t(), '00000000-0000-0000-0000-000000000051', '$D', 'CREDIT', 'N', 'ITS-OWN')" \
  -c "BEGIN" -c "SET LOCAL app.restoring = 'on'" -c "INSERT INTO purchases (id, tenant_id, supplier_id, date, payment_type, bill_no) VALUES ('M3', t(), '00000000-0000-0000-0000-000000000051', '$D', 'CREDIT', 'N')" -c "COMMIT" >/dev/null
is "4. named, restored" "SELECT string_agg(id || '=' || COALESCE(bill_id, 'as saved'), ' ' ORDER BY id) FROM purchases WHERE date = '$D'" 'M1=M1 M2=ITS-OWN M3=as saved'
echo "ok 4  supplier, payment type, ten minutes, deleted rows, a named bill and a restore: as before"

LINES="(SELECT jsonb_agg(jsonb_build_object('id', id, 'product_id', 'P', 'quantity', 10, 'total_amount', 50)) FROM purchases WHERE bill_id = 'Wa1')"
$PSQL -c "SELECT edit_purchase_bill(t(), 'Wa1', '00000000-0000-0000-0000-000000000051', 'CREDIT', '2026-12-02', 'N-9', $LINES, u()::text)" >/dev/null
is "5. edit" "SELECT string_agg(id || ' ' || bill_no, ', ' ORDER BY id) FROM purchases WHERE date = '2026-12-02'" 'Wa1 N-9, Wa2 N-9, Wb1 N-2, Wb2 N-2'
two "a1 a2 b1" "'N-1'" "'N-2'" Z 2026-12-10
is "5. figures" "SELECT rest('O') = rest('Z')" t
echo "ok 5  Edit bill changes its own bill only; each purchase is the same but for its bill"

for i in 1 2; do $PSQL -1 -f "$NU" 2> "$DIR/err" || die "6. $(cat "$DIR/err")"; done
is "6. catalog" "$CAT" "$C0"
two "a1 b1" "'N-1'" "'N-2'" U 2026-12-11
is "6. joins again" "SELECT bills('2026-12-11')" 'Ua1+Ub1'
echo "ok 6  undone, run twice, the catalog is as it was"
echo "ALL OK"
