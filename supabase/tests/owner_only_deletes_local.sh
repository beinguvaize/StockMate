#!/bin/sh
# Run owner_only_deletes_test.sql on a throwaway local Postgres 17, never on
# Supabase. Builds only the columns the rule and the test touch, installs the
# six functions 20270151 stands on with production's exact definitions
# (base64 of pg_get_functiondef, 6 Dec 2026, so the migration's md5 guards
# pass unchanged), applies 20270151, then runs the test.
#
#   supabase/tests/owner_only_deletes_local.sh
#
# Env: PG_BIN (default Postgres.app 17), OWNER_DEL_PORT (default 54332).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${OWNER_DEL_PORT:-54332}
HERE=$(cd "$(dirname "$0")" && pwd)
DIR=$(mktemp -d "${TMPDIR:-/tmp}/ownerdel.XXXXXX")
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
CREATE SCHEMA auth;
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT COALESCE(NULLIF(current_setting('request.jwt.claim.sub', true), ''),
                  NULLIF(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')::uuid
$$;
CREATE TABLE public.users (id text PRIMARY KEY, name text, tenant_id uuid, roles text[]);
CREATE TABLE public.price_lists (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid NOT NULL,
  product_id text, tier text, min_qty numeric DEFAULT 1, price numeric, updated_at timestamptz, deleted_at timestamptz);
CREATE TABLE public.estimates (id text PRIMARY KEY, tenant_id uuid NOT NULL, estimate_number text, status text,
  grand_total numeric, updated_at timestamptz, deleted_at timestamptz);
CREATE TABLE public.serial_numbers (id text PRIMARY KEY, tenant_id uuid NOT NULL, serial text, status text,
  updated_at timestamptz, deleted_at timestamptz);

DO $deps$
DECLARE b text;
BEGIN
  FOREACH b IN ARRAY ARRAY[
    -- auth.role()
    'Q1JFQVRFIE9SIFJFUExBQ0UgRlVOQ1RJT04gYXV0aC5yb2xlKCkKIFJFVFVSTlMgdGV4dAogTEFOR1VBR0Ugc3FsCiBTVEFCTEUKQVMgJGZ1bmN0aW9uJAogIHNlbGVjdCAKICBjb2FsZXNjZSgKICAgIG51bGxpZihjdXJyZW50X3NldHRpbmcoJ3JlcXVlc3Quand0LmNsYWltLnJvbGUnLCB0cnVlKSwgJycpLAogICAgKG51bGxpZihjdXJyZW50X3NldHRpbmcoJ3JlcXVlc3Quand0LmNsYWltcycsIHRydWUpLCAnJyk6Ompzb25iIC0+PiAncm9sZScpCiAgKTo6dGV4dAokZnVuY3Rpb24kCg==',
    -- current_tenant_id()
    'Q1JFQVRFIE9SIFJFUExBQ0UgRlVOQ1RJT04gcHVibGljLmN1cnJlbnRfdGVuYW50X2lkKCkKIFJFVFVSTlMgdXVpZAogTEFOR1VBR0Ugc3FsCiBTVEFCTEUgU0VDVVJJVFkgREVGSU5FUgogU0VUIHNlYXJjaF9wYXRoIFRPICdwdWJsaWMnCkFTICRmdW5jdGlvbiQKICBTRUxFQ1QgdGVuYW50X2lkIEZST00gcHVibGljLnVzZXJzIFdIRVJFIGlkID0gKGF1dGgudWlkKCkpOjp0ZXh0IExJTUlUIDE7CiRmdW5jdGlvbiQK',
    -- is_global_admin()
    'Q1JFQVRFIE9SIFJFUExBQ0UgRlVOQ1RJT04gcHVibGljLmlzX2dsb2JhbF9hZG1pbigpCiBSRVRVUk5TIGJvb2xlYW4KIExBTkdVQUdFIHNxbAogU1RBQkxFIFNFQ1VSSVRZIERFRklORVIKIFNFVCBzZWFyY2hfcGF0aCBUTyAncHVibGljJwpBUyAkZnVuY3Rpb24kCiAgU0VMRUNUIEVYSVNUUyAoCiAgICBTRUxFQ1QgMSBGUk9NIHB1YmxpYy51c2VycwogICAgIFdIRVJFIGlkID0gKGF1dGgudWlkKCkpOjp0ZXh0CiAgICAgICBBTkQgcm9sZXMgQD4gQVJSQVlbJ0dMT0JBTF9BRE1JTiddOjp0ZXh0W10KICApOwokZnVuY3Rpb24kCg==',
    -- is_tenant_admin()
    'Q1JFQVRFIE9SIFJFUExBQ0UgRlVOQ1RJT04gcHVibGljLmlzX3RlbmFudF9hZG1pbigpCiBSRVRVUk5TIGJvb2xlYW4KIExBTkdVQUdFIHNxbAogU1RBQkxFIFNFQ1VSSVRZIERFRklORVIKIFNFVCBzZWFyY2hfcGF0aCBUTyAncHVibGljJwpBUyAkZnVuY3Rpb24kCiAgU0VMRUNUIEVYSVNUUyAoCiAgICBTRUxFQ1QgMSBGUk9NIHB1YmxpYy51c2VycwogICAgIFdIRVJFIGlkID0gKGF1dGgudWlkKCkpOjp0ZXh0CiAgICAgICBBTkQgKHJvbGVzIEA+IEFSUkFZWydPV05FUiddOjp0ZXh0W10gT1Igcm9sZXMgQD4gQVJSQVlbJ0dMT0JBTF9BRE1JTiddOjp0ZXh0W10pCiAgKTsKJGZ1bmN0aW9uJAo=',
    -- is_restoring()
    'Q1JFQVRFIE9SIFJFUExBQ0UgRlVOQ1RJT04gcHVibGljLmlzX3Jlc3RvcmluZygpCiBSRVRVUk5TIGJvb2xlYW4KIExBTkdVQUdFIHNxbAogU1RBQkxFCiBTRVQgc2VhcmNoX3BhdGggVE8gJ3B1YmxpYycKQVMgJGZ1bmN0aW9uJAogIFNFTEVDVCBDT0FMRVNDRShjdXJyZW50X3NldHRpbmcoJ2FwcC5yZXN0b3JpbmcnLCB0cnVlKSwgJycpID0gJ29uJwokZnVuY3Rpb24kCg==',
    -- soft_delete_row()
    'Q1JFQVRFIE9SIFJFUExBQ0UgRlVOQ1RJT04gcHVibGljLnNvZnRfZGVsZXRlX3JvdygpCiBSRVRVUk5TIHRyaWdnZXIKIExBTkdVQUdFIHBscGdzcWwKIFNFQ1VSSVRZIERFRklORVIKQVMgJGZ1bmN0aW9uJApiZWdpbgogIC0tIEEgcmVzdG9yZSBwdXRzIGJhY2sgZXhhY3RseSB3aGF0IHdhcyBzYXZlZC4gVGhpcyB0cmlnZ2VyIHdvdWxkCiAgLS0gcmUtcG9zdCwgcmUtZGVyaXZlIG9yIHJld3JpdGUgaXQsIHNvIGl0IHN0YW5kcyBhc2lkZSB3aGlsZSBvbmUgcnVucy4KICBJRiBwdWJsaWMuaXNfcmVzdG9yaW5nKCkgVEhFTgogICAgSUYgVEdfT1AgPSAnREVMRVRFJyBUSEVOIFJFVFVSTiBPTEQ7IEVORCBJRjsKICAgIFJFVFVSTiBORVc7CiAgRU5EIElGOwoKICBleGVjdXRlIGZvcm1hdCgKICAgICd1cGRhdGUgJUkuJUkgc2V0IGRlbGV0ZWRfYXQgPSBub3coKSB3aGVyZSBpZCA9ICQxIGFuZCBkZWxldGVkX2F0IGlzIG51bGwnLAogICAgdGdfdGFibGVfc2NoZW1hLCB0Z190YWJsZV9uYW1lCiAgKSB1c2luZyBvbGQuaWQ7CiAgcmV0dXJuIG51bGw7IC0tIGNhbmNlbCB0aGUgcGh5c2ljYWwgZGVsZXRlCmVuZDsKJGZ1bmN0aW9uJAo='
  ] LOOP
    EXECUTE convert_from(decode(b, 'base64'), 'UTF8');
  END LOOP;
END
$deps$;
CREATE TRIGGER trg_soft_delete BEFORE DELETE ON public.estimates FOR EACH ROW EXECUTE FUNCTION public.soft_delete_row();
SQL

$PSQL -1 -f "$HERE/../migrations/20270151_owner_only_deletes.sql"
echo "migration applied: 20270151_owner_only_deletes.sql"
# The test always ends in RAISE EXCEPTION: ALL OK or the first failure.
OUT=$($PSQL -f "$HERE/owner_only_deletes_test.sql" 2>&1 || true)
echo "$OUT" | sed -n 's/.*ERROR: *//p'
echo "$OUT" | grep -q 'ALL OK' || exit 1
