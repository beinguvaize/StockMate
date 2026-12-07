#!/bin/sh
# Run purchase_cancel_test.sql on a throwaway local Postgres 17, never on
# Supabase. Minimal purchases table, production's exact is_restoring
# (base64 of pg_get_functiondef, 6 Dec 2026), a SECURITY DEFINER stand-in to
# show server functions pass, applies 20270156, then runs the test.
#
#   supabase/tests/purchase_cancel_local.sh
#
# Env: PG_BIN (default Postgres.app 17), PCANCEL_PORT (default 54334).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PCANCEL_PORT:-54334}
HERE=$(cd "$(dirname "$0")" && pwd)
DIR=$(mktemp -d "${TMPDIR:-/tmp}/pcancel.XXXXXX")
case "$PORT" in 5432) echo "refusing the default port 5432" >&2; exit 2;; esac
"$BIN/postgres" --version | grep -q ' 17\.' || { echo "need Postgres 17 at $BIN" >&2; exit 2; }
cleanup() { "$BIN/pg_ctl" -D "$DIR/data" -m fast stop >/dev/null 2>&1 || true; rm -rf "$DIR"; }
trap cleanup EXIT INT TERM

"$BIN/initdb" -D "$DIR/data" -U postgres -A trust -E UTF8 --locale-provider=icu --icu-locale=en-US --locale=en_US.UTF-8 >/dev/null
"$BIN/pg_ctl" -D "$DIR/data" -l "$DIR/pg.log" -w \
  -o "-p $PORT -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off -c TimeZone=Asia/Kolkata" start >/dev/null
PSQL="$BIN/psql -X -q -v ON_ERROR_STOP=1 -h 127.0.0.1 -p $PORT -U postgres -d postgres"

$PSQL <<'SQL'
CREATE ROLE anon NOLOGIN;
CREATE ROLE authenticated NOLOGIN;
CREATE ROLE service_role NOLOGIN;
CREATE TABLE public.purchases (id text PRIMARY KEY, tenant_id uuid, status text, total_amount numeric,
  updated_at timestamptz, deleted_at timestamptz);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.purchases TO anon, authenticated, service_role;
DO $deps$
BEGIN
  -- is_restoring()
  EXECUTE convert_from(decode('Q1JFQVRFIE9SIFJFUExBQ0UgRlVOQ1RJT04gcHVibGljLmlzX3Jlc3RvcmluZygpCiBSRVRVUk5TIGJvb2xlYW4KIExBTkdVQUdFIHNxbAogU1RBQkxFCiBTRVQgc2VhcmNoX3BhdGggVE8gJ3B1YmxpYycKQVMgJGZ1bmN0aW9uJAogIFNFTEVDVCBDT0FMRVNDRShjdXJyZW50X3NldHRpbmcoJ2FwcC5yZXN0b3JpbmcnLCB0cnVlKSwgJycpID0gJ29uJwokZnVuY3Rpb24kCg==', 'base64'), 'UTF8');
END
$deps$;
SQL

$PSQL -1 -f "$HERE/../migrations/20270156_purchase_cancel_is_a_delete.sql"
echo "migration applied: 20270156_purchase_cancel_is_a_delete.sql"
# A server function created AFTER the migration (its guard refuses any
# function that writes purchases.status), to show SECURITY DEFINER passes.
$PSQL <<'SQL'
CREATE FUNCTION public.__server_cancels(p text) RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $f$
BEGIN UPDATE public.purchases SET status = 'CANCELLED' WHERE id = p; END $f$;
GRANT EXECUTE ON FUNCTION public.__server_cancels(text) TO authenticated;
SQL
# The test always ends in RAISE EXCEPTION: ALL OK or the first failure.
OUT=$($PSQL -f "$HERE/purchase_cancel_test.sql" 2>&1 || true)
echo "$OUT" | sed -n 's/.*ERROR: *//p'
echo "$OUT" | grep -q 'ALL OK' || exit 1
