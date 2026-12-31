#!/bin/sh
# desktop_send (20270254): two copies of the same work at the same moment, and
# the undo, on a throwaway local Postgres 17, never on Supabase. This needs two
# connections, which the rolled-back DEV test cannot have.
#
# Builds only the tables desktop_send touches; the _till_* helpers are read from
# 20270184_till_sales.sql. Runs desktop_ops_test.sql too.
#
#   supabase/tests/desktop_ops_two_at_once_local.sh
#
# Env: PG_BIN (default Postgres.app 17), DESK_PORT (default 54341).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${DESK_PORT:-54341}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG="$HERE/../migrations"
DIR=$(mktemp -d "${TMPDIR:-/tmp}/deskops.XXXXXX")
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17 at $BIN" >&2; exit 2; }
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM
"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale=en_US.UTF-8 >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w \
  -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off" start >/dev/null
PSQL="$BIN/psql -X -q -At -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d postgres"

$PSQL <<'SQL'
CREATE ROLE anon NOLOGIN; CREATE ROLE authenticated NOLOGIN; CREATE ROLE service_role NOLOGIN;
CREATE SCHEMA auth; GRANT USAGE ON SCHEMA auth TO anon, authenticated;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
CREATE TABLE public.tenants (id uuid PRIMARY KEY, name text, slug text);
CREATE TABLE public.users (id text PRIMARY KEY, name text, tenant_id uuid, roles text[], status text, permissions jsonb, deleted_at timestamptz);
CREATE TABLE public.clients (id text PRIMARY KEY, name text, tenant_id uuid);
CREATE TABLE public._shop_devices (tenant_id uuid, device_id uuid, kind text, prefix text);
CREATE TABLE public.restore_jobs (id uuid, tenant_id uuid, created_by text, status text, source text, applied_at timestamptz);
CREATE FUNCTION public.current_tenant_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO 'public' AS $$
  SELECT tenant_id FROM public.users WHERE id = (auth.uid())::text AND deleted_at IS NULL AND upper(coalesce(status, '')) <> 'INACTIVE' $$;
CREATE FUNCTION public.shop_backup_excluded() RETURNS text[] LANGUAGE sql IMMUTABLE AS $f$
  SELECT ARRAY[
    'till_bill_exceptions'
  ]::text[]
$f$;
CREATE FUNCTION public.shop_backup_tables() RETURNS TABLE (table_name text) LANGUAGE sql STABLE AS $$
  SELECT c.table_name::text FROM information_schema.columns c
   WHERE c.table_schema = 'public' AND c.column_name = 'tenant_id' AND c.table_name <> ALL (public.shop_backup_excluded()) $$;
SQL
# The owner's list and its helpers, as the till's migration made them.
awk '
  /^CREATE TABLE public.till_bill_exceptions/ {p=1; stop=";"}
  /^CREATE FUNCTION public\.(_till_flag|_till_code|_till_retryable|till_can_review|till_exceptions_list)\(/ {p=1; stop="fn"}
  p {print}
  p && stop==";" && /^\);/ {p=0}
  p && stop=="fn" && /^\$function\$;/ {p=0}
' "$MIG/20270184_till_sales.sql" | $PSQL
before=$($PSQL -c "SELECT string_agg(md5(pg_get_constraintdef(oid)), ' ' ORDER BY conname) || md5((SELECT prosrc FROM pg_proc WHERE proname = 'shop_backup_excluded')) FROM pg_constraint WHERE conrelid = 'public.till_bill_exceptions'::regclass")
$PSQL -1 -f "$MIG/20270254_desktop_ops.sql"

out=$($PSQL -f "$HERE/desktop_ops_test.sql" 2>&1 || true)
echo "$out" | grep -q 'ALL OK (rolled back)' || { echo "$out"; exit 1; }
echo "desktop_ops_test.sql: ALL OK"
$PSQL -c "DROP FUNCTION IF EXISTS public._desktop_do_zz_test(jsonb, jsonb)"

# ── two at once ──
$PSQL <<'SQL'
INSERT INTO public.tenants VALUES ('00000000-0000-4000-8000-00000000000a', 'A', 'a');
INSERT INTO public.users (id, name, tenant_id, roles, status) VALUES ('00000000-0000-4000-8000-0000000000a1', 'a', '00000000-0000-4000-8000-00000000000a', ARRAY['OWNER'], 'ACTIVE');
INSERT INTO public._shop_devices VALUES ('00000000-0000-4000-8000-00000000000a', '00000000-0000-4000-8000-0000000000d1', 'DESKTOP', 'C1');
CREATE FUNCTION public._desktop_do_zz_slow(p_ctx jsonb, p_body jsonb) RETURNS jsonb LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO public.clients VALUES (gen_random_uuid()::text, 'slow', (p_ctx ->> 'tenant_id')::uuid);  -- no guard of its own
  PERFORM pg_sleep(1);
  RETURN '{"ref_id": "x"}'::jsonb;
END $$;
SQL
send() {
  $PSQL -c "SELECT set_config('request.jwt.claim.sub', '00000000-0000-4000-8000-0000000000a1', false)" \
    -c "SELECT 'reply ' || (r ->> 'ok') || ' ' || (r ->> 'duplicate') FROM public.desktop_send(jsonb_build_object('op_id', '$1', 'kind', 'ZZ_SLOW',
        'device_id', '00000000-0000-4000-8000-0000000000d1', 'client_at', '2026-12-24T10:00:00+05:30', 'offline', true, 'body', '{}'::jsonb)) r" | grep reply
}
send same-op-0001 > "$DIR/1" & a=$!
send same-op-0001 > "$DIR/2" & b=$!
send other-op-0001 > "$DIR/3" & c=$!
wait $a || true; wait $b || true; wait $c || true
got=$(sort "$DIR/1" "$DIR/2" "$DIR/3" | tr '\n' ',')
[ "$got" = "reply true false,reply true false,reply true true," ] || { echo "FAIL two at once: $got"; exit 1; }
n=$($PSQL -c "SELECT count(*) FROM public.clients")
[ "$n" = 2 ] || { echo "FAIL: $n rows for two pieces of work"; exit 1; }
echo "two at once: done once, the second copy got the first answer"

# ── the undo ──
if $PSQL -1 -f "$HERE/desktop_ops_undo.sql" 2>/dev/null; then echo "FAIL: undo ran over sent work"; exit 1; fi
$PSQL -c "TRUNCATE public.desktop_ops" -c "DROP FUNCTION public._desktop_do_zz_slow(jsonb, jsonb)"
$PSQL -1 -f "$HERE/desktop_ops_undo.sql"
after=$($PSQL -c "SELECT string_agg(md5(pg_get_constraintdef(oid)), ' ' ORDER BY conname) || md5((SELECT prosrc FROM pg_proc WHERE proname = 'shop_backup_excluded')) FROM pg_constraint WHERE conrelid = 'public.till_bill_exceptions'::regclass")
left=$($PSQL -c "SELECT count(*) FROM pg_proc WHERE proname = 'desktop_send' OR to_regclass('public.desktop_ops') IS NOT NULL")
[ "$before" = "$after" ] && [ "$left" = 0 ] || { echo "FAIL: undo is not exact"; exit 1; }
echo "undo: exact; it refuses while there is sent work"
