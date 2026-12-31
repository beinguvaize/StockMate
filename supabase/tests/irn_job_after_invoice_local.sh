#!/bin/sh
# 20270289 on a throwaway local Postgres 17, never on Supabase. The tables are
# supabase/reference/prod-tables.json with their keys; the functions are production's
# recorded bodies; the restore is 20261022 itself.
#
#   0. before, switch on: no invoice can be saved, in any of the three ways below
#   1. the migration: run twice, another body or another trigger refused, owner and grants kept
#   2. switch off: the invoices are saved, no job
#   3. switch on: an invoice written by the web, one of a credit bill (process_sale, web and phone)
#      and one of "Make GST invoice" (convert_sale_to_invoice): each saved, PENDING, with exactly one
#      job that carries the saved row; asking again adds none; the worker's answer lands on the invoice
#   4. a restore of the shop, and its undo, with the switch on: no job added or lost, no status changed
#   5. undone exactly, run twice
#
#   supabase/tests/irn_job_after_invoice_local.sh     (about 5 seconds)
#
# Env: PG_BIN (default Postgres.app 17), PG_TEST_PORT (default 54365).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PG_TEST_PORT:-54365}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG="$HERE/../migrations"
REF="$HERE/../reference"
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17 at $BIN" >&2; exit 2; }
DIR=$(mktemp -d "${TMPDIR:-/tmp}/irnjob.XXXXXX")
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale=C >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w \
  -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off -c autovacuum=off -c TimeZone=UTC" start >/dev/null
PSQL="$BIN/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d postgres"
N="$MIG/20270289_irn_job_after_invoice.sql";  NU="$HERE/irn_job_after_invoice_undo.sql"
die() { echo "FAIL $*" >&2; exit 1; }
is() { case "$2" in $3) ;; *) die "$1: $2, wanted $3";; esac; }
run() { $PSQL -1 -f "$1" 2> "$DIR/err" || die "$2 $(cat "$DIR/err")"; }
refused() { $PSQL -1 -f "$1" > "$DIR/err" 2>&1 && die "$3"; grep -q "$2" "$DIR/err" || die "$3 $(cat "$DIR/err")"; }
q() { $PSQL -c "$1" 2>&1 || true; }
def() { awk -v n="public.$1(" '
    !done && /^CREATE (OR REPLACE )?FUNCTION/ && index($0, n) { on = 1 }
    on { print; if ($0 ~ /^(END; )?\$(function|fn)\$;?$/) { on = 0; done = 1; print ";" } }' "$MIG"/$2; }

$PSQL -v j="$(cat "$REF/prod-tables.json")" <<'SQL'
SET client_min_messages = warning;
CREATE ROLE anon NOLOGIN;  CREATE ROLE authenticated NOLOGIN;  CREATE ROLE service_role NOLOGIN;
CREATE SCHEMA auth;  CREATE FUNCTION uuid_generate_v4() RETURNS uuid LANGUAGE sql AS 'SELECT gen_random_uuid()';
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000aa'::uuid $$;
CREATE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $$ SELECT NULL::text $$;
CREATE TEMP TABLE j AS SELECT jsonb_object_agg(key, value) AS t FROM jsonb_each(:'j'::jsonb -> 'tables') WHERE key !~ '^gl_';
DO $$
DECLARE k text; r record;
BEGIN
  FOR k IN SELECT jsonb_object_keys(t) FROM j LOOP
    EXECUTE (SELECT format('CREATE TABLE public.%I (%s)', k, string_agg(format('%I %s %s %s', c ->> 'name', replace(c ->> 'type', 'ARRAY', 'text[]'),
        CASE WHEN c ->> 'name' = 'line_total' THEN 'GENERATED ALWAYS AS (quantity * rate) STORED'
             WHEN c ->> 'default' ~ 'nextval|current_tenant' THEN '' ELSE 'DEFAULT ' || (c ->> 'default') END,
        CASE WHEN NOT (c ->> 'nullable')::boolean THEN 'NOT NULL' END), ', ' ORDER BY o))
      FROM j, jsonb_array_elements(t -> k -> 'columns') WITH ORDINALITY x(c, o));
  END LOOP;
  FOR r IN SELECT x.k, c ->> 'name' AS name, c ->> 'def' AS def FROM j, jsonb_object_keys(t) x(k), jsonb_array_elements(t -> x.k -> 'constraints') c
            WHERE c ->> 'kind' IN ('primary key', 'unique') OR c ->> 'name' IN ('e_invoice_irn_invoice_id_fkey', 'invoices_sale_id_fkey', 'invoices_client_id_fkey', 'sale_items_sale_id_fkey')
            ORDER BY c ->> 'kind' = 'foreign key', x.k, c ->> 'name' LOOP
    EXECUTE format('ALTER TABLE public.%I ADD CONSTRAINT %I %s', r.k, r.name, r.def);
  END LOOP;
END $$;
ALTER TABLE sales ADD COLUMN IF NOT EXISTS gst_after_discount boolean, ADD COLUMN IF NOT EXISTS bill_no text, ADD COLUMN IF NOT EXISTS receipt_paid numeric NOT NULL DEFAULT 0;
SQL
{ echo 'SET client_min_messages = warning; SET check_function_bodies = off;'
  for f in "$REF"/prod-functions/*.sql; do cat "$f"; echo ';'; done
  def convert_sale_to_invoice 20270197_record_convert_sale_to_invoice.sql
  def enqueue_irn_request 20270131_close_access_holes.sql
  for f in claim_next_irn_jobs complete_irn_job; do def $f 20270200_record_e_invoice_irn_functions.sql; done
  # the restore: its tables, the list of the shop's tables, and the functions
  sed -n '/^CREATE TABLE IF NOT EXISTS public.restore_jobs/,/^-- ── 8. permissions/p' "$MIG/20261022_restore_a_shop_exactly.sql"
} > "$DIR/bodies.sql"
$PSQL -f "$DIR/bodies.sql" 2> "$DIR/err" || die "0. $(cat "$DIR/err")"
$PSQL <<'SQL'
REVOKE ALL ON FUNCTION tg_auto_enqueue_irn() FROM PUBLIC;  GRANT EXECUTE ON FUNCTION tg_auto_enqueue_irn() TO service_role;
CREATE OR REPLACE FUNCTION public.current_tenant_id() RETURNS uuid LANGUAGE sql STABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000b1'::uuid $$;
CREATE TRIGGER trg_invoices_auto_irn BEFORE INSERT ON public.invoices FOR EACH ROW EXECUTE FUNCTION tg_auto_enqueue_irn();
CREATE FUNCTION t() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000b1'::uuid $$;
CREATE FUNCTION u() RETURNS uuid LANGUAGE sql IMMUTABLE AS $$ SELECT '00000000-0000-0000-0000-0000000000aa'::uuid $$;
INSERT INTO users (id, tenant_id, roles) VALUES (u()::text, t(), '{OWNER}');
INSERT INTO inventory_locations (id, tenant_id, name, type) VALUES ('00000000-0000-0000-0000-0000000000c1', t(), 'Main', 'WAREHOUSE');
INSERT INTO business_profile (id, tenant_id, auto_irn_enabled) VALUES ('BP', t(), false);
INSERT INTO clients (id, tenant_id, name) VALUES ('C1', t(), 'Customer');
INSERT INTO products (id, tenant_id, name) VALUES ('P1', t(), 'Rice');
INSERT INTO inventory_balances (tenant_id, product_id, location_id, quantity) VALUES (t(), 'P1', '00000000-0000-0000-0000-0000000000c1', 1000);
SQL
# the three ways an invoice is written
web() { q "SET ROLE authenticated; INSERT INTO invoices (id, tenant_id, invoice_number, grand_total) VALUES ('$1', t(), 'INV/x/$1', 10) RETURNING 'ok'"; }
bill() { q "SELECT 'ok' FROM (SELECT process_sale('$1', p_shop_id => ${2:-NULL}, p_items => '[{\"id\":\"P1\",\"name\":\"Rice\",\"quantity\":1,\"rate\":10}]', p_total_amount => 10, p_payment_method => '${3:-CASH}', p_payment_status => '${4:-PAID}', p_date => '2026-12-05', p_user_id => u(), p_tenant_id => t())) x"; }
gst() { q "SELECT convert_sale_to_invoice('$1', u(), NULL, 'Name', '32ABCDE1234F1Z5') ->> 'invoice_number'"; }
switch() { $PSQL -c "UPDATE business_profile SET auto_irn_enabled = $1"; }
$PSQL -c "GRANT ALL ON invoices TO authenticated" -c "GRANT EXECUTE ON FUNCTION t() TO authenticated"
rows() { $PSQL -c "SELECT count(*) FROM invoices"; }
jobs() { $PSQL -c "SELECT count(*) FROM e_invoice_irn"; }
state() { $PSQL -c "SELECT md5(prosrc) || proowner || proacl::text || prosecdef || proconfig::text || (SELECT string_agg(pg_get_triggerdef(oid), ' ' ORDER BY tgname) FROM pg_trigger WHERE tgrelid = 'invoices'::regclass AND NOT tgisinternal) FROM pg_proc WHERE proname = 'tg_auto_enqueue_irn'"; }

# ---- 0. before
is "0. a cash bill" "$(bill S0)" ok
switch true
for x in "$(web W0)" "$(bill S1 "'C1'" CREDIT UNPAID)" "$(gst S0)"; do is "0. before" "$x" '*e_invoice_irn_invoice_id_fkey*'; done
is "0. rows" "$(rows)/$(jobs)/$($PSQL -c "SELECT count(*) FROM sales WHERE id = 'S1'")" 0/0/0
echo "ok 0  before, switch on: the web's invoice, a credit bill and Make GST invoice are all refused, nothing is saved"

# ---- 1. the migration
S0=$(state)
$PSQL -c "CREATE TRIGGER other AFTER INSERT ON invoices FOR EACH ROW EXECUTE FUNCTION tg_auto_enqueue_irn()"
refused "$N" 'are not the ones this was written for' "1. it ran beside another trigger";  $PSQL -c "DROP TRIGGER other ON invoices"
$PSQL -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('tg_auto_enqueue_irn'::regproc), 'IRN-', 'IRM-'); END \$x\$"
refused "$N" 'is not the body this was written for' "1. it changed another body"
$PSQL -c "DO \$x\$ BEGIN EXECUTE replace(pg_get_functiondef('tg_auto_enqueue_irn'::regproc), 'IRM-', 'IRN-'); END \$x\$";  [ "$(state)" = "$S0" ] || die "1."
run "$N" "1.";  S1=$(state);  run "$N" "1.";  [ "$(state)" = "$S1" ] || die "1. the second run changed something"
[ "$(echo "$S0" | cut -c33- | sed 's/CREATE.*//')" = "$(echo "$S1" | cut -c33- | sed 's/CREATE.*//')" ] || die "1. owner, grants or settings"
echo "ok 1  run twice; another body or trigger refused; owner, grants and settings kept"

# ---- 2. switch off
switch false
is "2. web" "$(web W1)" ok;  is "2. credit bill" "$(bill S2 "'C1'" CREDIT UNPAID)" ok;  is "2. gst" "$(gst S0)" 'INV/*'
is "2. rows" "$(rows)/$(jobs)/$($PSQL -c "SELECT count(*) FROM invoices WHERE irn_status = 'PENDING'")" 3/0/0
echo "ok 2  switch off: saved, no job, no status"

# ---- 3. switch on
switch true
is "3. web" "$(web W2)" ok;  is "3. credit bill" "$(bill S3 "'C1'" CREDIT UNPAID)" ok;  bill S4 > /dev/null;  G=$(gst S4);  is "3. gst" "$G" 'INV/*'
is "3. rows" "$(rows)/$(jobs)" 6/3
ONE="SELECT count(*) || ' ' || bool_and(i.irn_status = 'PENDING' AND n = 1 AND j.status = 'PENDING' AND j.tenant_id = i.tenant_id AND j.request_payload ->> 'invoice_number' = i.invoice_number
  AND (j.request_payload ->> 'grand_total')::numeric = i.grand_total AND j.request_payload -> 'items' IS NOT DISTINCT FROM to_jsonb(i) -> 'items')
  FROM invoices i JOIN e_invoice_irn j ON j.invoice_id = i.id, LATERAL (SELECT count(*) n FROM e_invoice_irn x WHERE x.invoice_id = i.id) y"
is "3. one job each, as saved" "$($PSQL -c "$ONE")" '3 true'
is "3. the button" "$($PSQL -c "SELECT enqueue_irn_request('W2', u()) ->> 'already_existed'")" true
q "INSERT INTO invoices (id, tenant_id) VALUES ('W2', t()) ON CONFLICT (id) DO NOTHING" > /dev/null;  q "INSERT INTO invoices (id, tenant_id) VALUES ('W2', t())" > /dev/null
is "3. asked again: no more jobs" "$(gst S4)/$(jobs)" "$G/3"
$PSQL -c "BEGIN" -c "INSERT INTO invoices (id, tenant_id) VALUES ('W3', t())" -c "ROLLBACK";  is "3. rolled back" "$(rows)/$(jobs)" 6/3
$PSQL -c "INSERT INTO invoices (id, tenant_id, irn, irn_status) VALUES ('W4', t(), 'known', 'SUCCESS')";  is "3. has an IRN already" "$(jobs)" 3
$PSQL -c "SELECT count(*) FROM claim_next_irn_jobs(1)" > /dev/null
$PSQL -c "SELECT complete_irn_job(id, true, 'IRNX') FROM e_invoice_irn WHERE status = 'PROCESSING'" > /dev/null
is "3. the worker's answer" "$($PSQL -c "SELECT count(*) FROM invoices i JOIN e_invoice_irn j ON j.invoice_id = i.id WHERE i.irn = 'IRNX' AND i.irn_status = 'SUCCESS' AND j.status = 'SUCCESS'")" 1
echo "ok 3  switch on: each of the three saved with exactly one job; asking again adds none; the answer lands on the invoice"

# ---- 4. a restore of the shop
$PSQL -c "INSERT INTO invoices (id, tenant_id, irn_status) VALUES ('W5', t(), NULL)" -c "DELETE FROM e_invoice_irn WHERE invoice_id = 'W5'" -c "UPDATE invoices SET irn_status = NULL WHERE id = 'W5'"
all() { $PSQL -c "SELECT (SELECT md5(string_agg((to_jsonb(i) - 'updated_at')::text, '|' ORDER BY id)) FROM invoices i) || ' ' || (SELECT count(*) || md5(string_agg((to_jsonb(j) - 'updated_at')::text, '|' ORDER BY id)) FROM e_invoice_irn j)"; }
A0=$(all)
JOB=$($PSQL -c "SELECT restore_begin(t())")
$PSQL -c "DO \$x\$ DECLARE r record; v jsonb; BEGIN FOR r IN SELECT * FROM shop_backup_tables() WHERE mode = 'RESTORE' LOOP
  EXECUTE format('SELECT COALESCE(jsonb_agg(to_jsonb(x)), ''[]'') FROM %I x WHERE tenant_id = t()', r.table_name) INTO v;
  PERFORM restore_stage('$JOB', r.table_name, 0, v); END LOOP; END \$x\$"
$PSQL -c "SELECT restore_apply('$JOB')" > /dev/null 2>&1;  [ "$(all)" = "$A0" ] || die "4. the restore changed an invoice or a job"
$PSQL -c "SELECT restore_undo('$JOB')" > /dev/null 2>&1;  [ "$(all)" = "$A0" ] || die "4. its undo changed an invoice or a job"
is "4. after it" "$(web W6)/$(jobs)" ok/4
echo "ok 4  a restore and its undo with the switch on: the same invoices, the same jobs; the next invoice has its job"

# ---- 5.
for i in 1 2; do run "$NU" "5."; [ "$(state)" = "$S0" ] || die "5. undo is not exact"; done
echo "ok 5  undone exactly, run twice"
echo "ALL OK"
