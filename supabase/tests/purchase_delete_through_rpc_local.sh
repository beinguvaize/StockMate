#!/bin/sh
# Run purchase_delete_through_rpc_test.sql on a throwaway local Postgres 17,
# never on Supabase. Builds a minimal purchases table, installs production's
# exact soft_delete_row and is_restoring (base64 of pg_get_functiondef,
# 6 Dec 2026) and SECURITY DEFINER stand-ins for delete_purchase and
# edit_purchase_bill (same signatures), applies 20270152 with v_strict false
# (the stand-ins are not production's bodies), then runs the test.
#
#   supabase/tests/purchase_delete_through_rpc_local.sh
#
# Env: PG_BIN (default Postgres.app 17), PDEL_PORT (default 54333).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PDEL_PORT:-54333}
HERE=$(cd "$(dirname "$0")" && pwd)
DIR=$(mktemp -d "${TMPDIR:-/tmp}/pdel.XXXXXX")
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
CREATE TABLE public.purchases (id text PRIMARY KEY, tenant_id uuid, bill_id text, status text,
  total_amount numeric, updated_at timestamptz, deleted_at timestamptz);
GRANT SELECT, INSERT, UPDATE, DELETE ON public.purchases TO anon, authenticated, service_role;
DO $deps$
DECLARE b text;
BEGIN
  FOREACH b IN ARRAY ARRAY[
    -- is_restoring()
    'Q1JFQVRFIE9SIFJFUExBQ0UgRlVOQ1RJT04gcHVibGljLmlzX3Jlc3RvcmluZygpCiBSRVRVUk5TIGJvb2xlYW4KIExBTkdVQUdFIHNxbAogU1RBQkxFCiBTRVQgc2VhcmNoX3BhdGggVE8gJ3B1YmxpYycKQVMgJGZ1bmN0aW9uJAogIFNFTEVDVCBDT0FMRVNDRShjdXJyZW50X3NldHRpbmcoJ2FwcC5yZXN0b3JpbmcnLCB0cnVlKSwgJycpID0gJ29uJwokZnVuY3Rpb24kCg==',
    -- soft_delete_row()
    'Q1JFQVRFIE9SIFJFUExBQ0UgRlVOQ1RJT04gcHVibGljLnNvZnRfZGVsZXRlX3JvdygpCiBSRVRVUk5TIHRyaWdnZXIKIExBTkdVQUdFIHBscGdzcWwKIFNFQ1VSSVRZIERFRklORVIKQVMgJGZ1bmN0aW9uJApiZWdpbgogIC0tIEEgcmVzdG9yZSBwdXRzIGJhY2sgZXhhY3RseSB3aGF0IHdhcyBzYXZlZC4gVGhpcyB0cmlnZ2VyIHdvdWxkCiAgLS0gcmUtcG9zdCwgcmUtZGVyaXZlIG9yIHJld3JpdGUgaXQsIHNvIGl0IHN0YW5kcyBhc2lkZSB3aGlsZSBvbmUgcnVucy4KICBJRiBwdWJsaWMuaXNfcmVzdG9yaW5nKCkgVEhFTgogICAgSUYgVEdfT1AgPSAnREVMRVRFJyBUSEVOIFJFVFVSTiBPTEQ7IEVORCBJRjsKICAgIFJFVFVSTiBORVc7CiAgRU5EIElGOwoKICBleGVjdXRlIGZvcm1hdCgKICAgICd1cGRhdGUgJUkuJUkgc2V0IGRlbGV0ZWRfYXQgPSBub3coKSB3aGVyZSBpZCA9ICQxIGFuZCBkZWxldGVkX2F0IGlzIG51bGwnLAogICAgdGdfdGFibGVfc2NoZW1hLCB0Z190YWJsZV9uYW1lCiAgKSB1c2luZyBvbGQuaWQ7CiAgcmV0dXJuIG51bGw7IC0tIGNhbmNlbCB0aGUgcGh5c2ljYWwgZGVsZXRlCmVuZDsKJGZ1bmN0aW9uJAo='
  ] LOOP
    EXECUTE convert_from(decode(b, 'base64'), 'UTF8');
  END LOOP;
END
$deps$;
CREATE TRIGGER trg_soft_delete BEFORE DELETE ON public.purchases FOR EACH ROW EXECUTE FUNCTION public.soft_delete_row();
-- stand-ins: same signatures, SECURITY DEFINER, owner postgres, as on production
CREATE FUNCTION public.delete_purchase(p_tenant_id uuid, p_purchase_id text, p_whole_bill boolean DEFAULT true)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $f$
BEGIN
  UPDATE public.purchases SET deleted_at = now(), updated_at = now()
   WHERE id = p_purchase_id AND tenant_id = p_tenant_id;
  RETURN jsonb_build_object('deleted_lines', 1);
END $f$;
CREATE FUNCTION public.edit_purchase_bill(p_tenant_id uuid, p_bill_id text, a text, b text, c text, d text, p_lines jsonb, e text, f text)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path TO 'public' AS $f$
BEGIN
  -- a removed line: the real function soft-deletes it like this
  UPDATE public.purchases SET deleted_at = now() WHERE bill_id = p_bill_id AND tenant_id = p_tenant_id AND id = a;
  RETURN '{}'::jsonb;
END $f$;
REVOKE ALL ON FUNCTION public.delete_purchase(uuid,text,boolean), public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.delete_purchase(uuid,text,boolean), public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text) TO authenticated, service_role;
SQL

sed 's/v_strict boolean := true;/v_strict boolean := false;/' \
  "$HERE/../migrations/20270152_purchase_delete_only_through_delete_purchase.sql" | $PSQL -1 -f -
echo "migration applied (non-strict): 20270152_purchase_delete_only_through_delete_purchase.sql"
# The test always ends in RAISE EXCEPTION: ALL OK or the first failure.
OUT=$($PSQL -f "$HERE/purchase_delete_through_rpc_test.sql" 2>&1 || true)
echo "$OUT" | sed -n 's/.*ERROR: *//p'
echo "$OUT" | grep -q 'ALL OK' || exit 1
