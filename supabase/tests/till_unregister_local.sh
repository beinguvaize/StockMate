#!/bin/sh
# Run till_unregister_test.sql on a throwaway local Postgres 17, never on Supabase.
# The till's tables and functions are the ones of the migrations, cut out of the
# files; the rest (shops, logins, bills) has only the columns they touch.
#
#   supabase/tests/till_unregister_local.sh
#
# Env: PG_BIN (default Postgres.app 17), TILL_PORT (default 54341).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${TILL_PORT:-54341}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG="$HERE/../migrations"
DIR=$(mktemp -d "${TMPDIR:-/tmp}/tillout.XXXXXX")
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17 at $BIN" >&2; exit 2; }
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM

"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale=en_US.UTF-8 >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w \
  -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off -c TimeZone=Asia/Kolkata" start >/dev/null
PSQL="$BIN/psql -X -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d postgres"

$PSQL <<'SQL'
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN;
CREATE SCHEMA auth;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT COALESCE(NULLIF(current_setting('request.jwt.claim.sub', true), ''),
                  NULLIF(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')::uuid
$$;
CREATE TABLE public.tenants (id uuid PRIMARY KEY, name text, slug text, plan text, status text);
CREATE TABLE public.users (id text PRIMARY KEY, name text, tenant_id uuid, roles text[], permissions jsonb, status text, deleted_at timestamptz);
CREATE TABLE public.business_profile (tenant_id uuid, tax_mode text, block_negative_stock boolean, gst_registration_type text, state_code text);
CREATE TABLE public.invoice_counters (tenant_id uuid, series text, fy text, last_number int, PRIMARY KEY (tenant_id, series, fy));
CREATE TABLE public.sales (id text PRIMARY KEY, tenant_id uuid, bill_no text, voided_at timestamptz, deleted_at timestamptz, "totalAmount" numeric, "paidAmount" numeric, "paymentStatus" text, "paymentMethod" text);
CREATE TABLE public.client_payments (id uuid PRIMARY KEY, tenant_id uuid);
CREATE TABLE public.purchases (id uuid PRIMARY KEY, tenant_id uuid);
CREATE TABLE public.supplier_payments (id uuid PRIMARY KEY, tenant_id uuid);
CREATE FUNCTION public.is_restoring() RETURNS boolean LANGUAGE sql STABLE AS $$ SELECT false $$;
CREATE TABLE public.client_refunds (id uuid PRIMARY KEY, tenant_id uuid, device_id uuid);
CREATE FUNCTION public.current_tenant_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
  SELECT tenant_id FROM public.users WHERE id = (auth.uid())::text LIMIT 1 $$;
CREATE FUNCTION public.get_my_effective_plan() RETURNS text LANGUAGE sql STABLE AS $$ SELECT 'PRO'::text $$;
CREATE FUNCTION public.shop_backup_excluded() RETURNS text[] LANGUAGE sql IMMUTABLE AS $$ SELECT ARRAY['x'
  ]::text[]$$;
CREATE FUNCTION public.shop_backup_tables() RETURNS TABLE (table_name text) LANGUAGE sql STABLE AS $$ SELECT 'sales'::text $$;
SQL

cut() { awk -v a="$2" -v b="$3" 'index($0, a) == 1 { p = 1 } b != "" && index($0, b) == 1 { p = 0 } p' "$MIG/$1"; }
cut 20270120_device_bill_series.sql "-- ── 1. devices" "-- ── 2. the number" | $PSQL -1
cut 20270120_device_bill_series.sql "-- ── 3. register a device" "-- ── 4. series status" | $PSQL -1
$PSQL -1 -f "$MIG/20270121_entry_device_id.sql"
cut "$(basename "$MIG"/20270123_*.sql)" "CREATE FUNCTION public._escrow_owner_tenant" "CREATE FUNCTION public._escrow_log" | $PSQL -1
cut 20270184_till_sales.sql "-- ── 2. tables" "" | $PSQL -1
$PSQL -1 -f "$MIG/20270185_till_shifts_keys_status.sql"
$PSQL -1 -f "$MIG/20270268_till_unregister.sql"
echo "applied: 20270268_till_unregister.sql"

FAIL=0
# It always ends in RAISE EXCEPTION: ALL OK or the first failure.
OUT=$($PSQL -f "$HERE/till_unregister_test.sql" 2>&1 || true)
echo "till_unregister_test.sql: $(echo "$OUT" | sed -n 's/.*ERROR: *//p' | head -1)"
echo "$OUT" | grep -q 'ALL OK' || { FAIL=1; echo "$OUT" | tail -5; }

# The undo, on a database where nothing was removed, and then the migration again
# (which stops unless the undo put back the two bodies it replaced).
$PSQL -f "$HERE/till_unregister_undo.sql" && $PSQL -1 -f "$MIG/20270268_till_unregister.sql" && echo "undone and applied again"

# In the same moment: two connections, the first one stays open until the second
# one waits for it. The bill goes straight into till_sales (process_sale and the
# shop's products are not on this database).
$PSQL <<'SQL'
INSERT INTO tenants (id, name, plan, status) VALUES ('00000000-0000-4000-8000-0000000000b1', 'A', 'PRO', 'ACTIVE');
INSERT INTO users (id, name, tenant_id, roles) VALUES ('00000000-0000-4000-8000-0000000000a1', 'owner', '00000000-0000-4000-8000-0000000000b1', '{OWNER}');
CREATE FUNCTION t_me() RETURNS void LANGUAGE sql AS $$ SELECT set_config('request.jwt.claims', jsonb_build_object('sub', '00000000-0000-4000-8000-0000000000a1',
  'role', 'authenticated', 'aal', 'aal2')::text, false) $$;
CREATE FUNCTION t_do(p_what text, d uuid) RETURNS text LANGUAGE plpgsql AS $$
DECLARE r jsonb;
BEGIN
  PERFORM t_me();
  CASE p_what
    WHEN 'removal' THEN r := till_unregister(d);
    WHEN 'shift' THEN r := till_shift_open(jsonb_build_object('shift_id', gen_random_uuid(), 'device_id', d, 'opened_at', '2026-12-24T10:00:00+05:30', 'opening_cash', 0));
    WHEN 'key' THEN r := till_key_deposit(d, repeat('B', 43), 1, 'tkw1.0a1b2c3d.' || repeat('n', 16) || '.' || repeat('c', 64));
    WHEN 'bill' THEN
      INSERT INTO till_sales (sale_id, tenant_id, device_id, bill_no, offline, billed_at, booked_by, payload, payload_hash, server_total, server_tax, discount, booked_method)
      VALUES ('S' || d, '00000000-0000-4000-8000-0000000000b1', d, 'C1/26-27/1', false, now(), 'x', '{}', 'x', 1, 0, 0, 'CASH');
      r := '{"ok": true}';
  END CASE;
  RETURN CASE WHEN (r ->> 'ok')::boolean THEN 'ok' ELSE COALESCE(r ->> 'reason', r ->> 'code') END;
EXCEPTION WHEN invalid_parameter_value THEN RETURN split_part(SQLERRM, ':', 1);
END $$;
SQL
race() {  # first, second, what the second one must answer
  D=$($PSQL -At -c "SELECT gen_random_uuid()")
  $PSQL -c "SELECT t_me()" -c "SELECT till_register('$D')" >/dev/null
  printf "BEGIN;\nSELECT 'first ' || t_do('$1', '$D');\nDO \$w\$ BEGIN FOR i IN 1..200 LOOP PERFORM pg_sleep(0.05); PERFORM pg_stat_clear_snapshot(); EXIT WHEN EXISTS (SELECT 1 FROM pg_stat_activity WHERE pg_backend_pid() = ANY (pg_blocking_pids(pid))); END LOOP; END \$w\$;\nCOMMIT;\n" > "$DIR/first.sql"
  $PSQL -At -f "$DIR/first.sql" > "$DIR/first.out" 2>&1 & P=$!
  until [ "$($PSQL -At -c "SELECT count(*) FROM pg_stat_activity WHERE wait_event = 'PgSleep'")" = 1 ]; do kill -0 $P 2>/dev/null || break; sleep 0.05; done
  GOT=$($PSQL -At -c "SELECT t_do('$2', '$D')" 2>&1); wait $P || true
  # a removed till has no bill, no shift and no living key
  LEFT=$($PSQL -At -c "SELECT count(*) FROM _shop_devices d WHERE d.kind = 'REMOVED' AND d.device_id = '$D' AND (EXISTS (SELECT 1 FROM till_sales s WHERE s.device_id = d.device_id)
    OR EXISTS (SELECT 1 FROM till_shift_sessions s WHERE s.device_id = d.device_id) OR EXISTS (SELECT 1 FROM _till_key_escrow k WHERE k.device_id = d.device_id AND k.revoked_at IS NULL))")
  if [ "$(cat "$DIR/first.out")" = "first ok" ] && [ "$GOT" = "$3" ] && [ "$LEFT" = 0 ]; then echo "same moment, $1 then $2: $GOT"
  else FAIL=1; echo "FAIL same moment, $1 then $2: $(cat "$DIR/first.out"), then $GOT (want $3), left behind: $LEFT"; fi
}
race bill removal has_entries;  race removal bill TILL_DEVICE_UNKNOWN
race shift removal has_entries; race removal shift TILL_DEVICE_UNKNOWN
race key removal ok;            race removal key TILL_DEVICE_UNKNOWN

if $PSQL -f "$HERE/till_unregister_undo.sql" >/dev/null 2>&1; then FAIL=1; echo "the undo ran over a removed till"; else echo "the undo refuses once a till was removed"; fi
exit $FAIL
