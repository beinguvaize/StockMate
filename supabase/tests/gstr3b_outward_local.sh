#!/bin/sh
# Run gstr3b_outward_test.sql on a throwaway local Postgres 17, never on
# Supabase. Builds only the columns get_gstr3b_outward and the test touch,
# installs the four functions it depends on with production's exact bodies
# (base64 of prosrc, 6 Dec 2026), applies 20270147, then runs the test.
#
#   supabase/tests/gstr3b_outward_local.sh
#
# Env: PG_BIN (default Postgres.app 17), GSTR3B_PORT (default 54331).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${GSTR3B_PORT:-54331}
HERE=$(cd "$(dirname "$0")" && pwd)
DIR=$(mktemp -d "${TMPDIR:-/tmp}/gstr3b.XXXXXX")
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
CREATE SCHEMA auth;
-- Supabase's auth.uid(): the JWT subject.
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT COALESCE(NULLIF(current_setting('request.jwt.claim.sub', true), ''),
                  NULLIF(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')::uuid
$$;
-- Supabase revokes EXECUTE on new functions from PUBLIC by default privileges;
-- not done here, so the migration's own REVOKE is what is tested.
CREATE TABLE public.tenants (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text, slug text);
CREATE TABLE public.users (id text PRIMARY KEY, name text, tenant_id uuid, roles text[]);
CREATE TABLE public.business_profile (id text PRIMARY KEY, tenant_id uuid, name text, state text, tax_mode text,
  timezone text, gst_no text, deleted_at timestamptz);
CREATE TABLE public.clients (id text PRIMARY KEY, tenant_id uuid, name text, state text, gstin text, gst_no text,
  deleted_at timestamptz);
CREATE TABLE public.sales (id text PRIMARY KEY, tenant_id uuid, "shopId" text, "customerInfo" jsonb, items jsonb,
  subtotal numeric, discount numeric, tax numeric, "totalAmount" numeric, date text, status text, "paymentStatus" text,
  voided_at timestamptz, deleted_at timestamptz, round_off numeric, place_of_supply text);
CREATE TABLE public.sale_items (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid, sale_id text REFERENCES public.sales(id),
  line_no int, product_id text, product_name text, quantity numeric, rate numeric, tax_rate numeric DEFAULT 0,
  cess_rate numeric DEFAULT 0, line_total numeric GENERATED ALWAYS AS (quantity * rate) STORED, discount numeric DEFAULT 0,
  deleted_at timestamptz);
CREATE TABLE public.sales_returns (id text PRIMARY KEY, tenant_id uuid, sale_id text, client_id text, items jsonb,
  total_amount numeric, date date, deleted_at timestamptz);
CREATE TABLE public.sales_return_items (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid,
  return_id text REFERENCES public.sales_returns(id) ON DELETE CASCADE, line_no int, product_id text, product_name text,
  quantity numeric, rate numeric, tax_rate numeric DEFAULT 0, cess_rate numeric DEFAULT 0,
  line_total numeric GENERATED ALWAYS AS (quantity * rate) STORED, deleted_at timestamptz);
CREATE TABLE public.invoices (id text PRIMARY KEY, tenant_id uuid, sale_id text, invoice_number text, grand_total numeric,
  taxable_amount numeric, cgst_amount numeric, sgst_amount numeric, igst_amount numeric, is_interstate boolean,
  place_of_supply text, created_at timestamptz DEFAULT now(), deleted_at timestamptz);

DO $deps$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('current_tenant_id()', 'uuid', 'sql STABLE SECURITY DEFINER SET search_path = public',
     'CiAgU0VMRUNUIHRlbmFudF9pZCBGUk9NIHB1YmxpYy51c2VycyBXSEVSRSBpZCA9IChhdXRoLnVpZCgpKTo6dGV4dCBMSU1JVCAxOwo='),
    ('is_global_admin()', 'boolean', 'sql STABLE SECURITY DEFINER SET search_path = public',
     'CiAgU0VMRUNUIEVYSVNUUyAoCiAgICBTRUxFQ1QgMSBGUk9NIHB1YmxpYy51c2VycwogICAgIFdIRVJFIGlkID0gKGF1dGgudWlkKCkpOjp0ZXh0CiAgICAgICBBTkQgcm9sZXMgQD4gQVJSQVlbJ0dMT0JBTF9BRE1JTiddOjp0ZXh0W10KICApOwo='),
    ('sale_gst_amount(p_sale_id text, p_tax_mode text, p_total numeric)', 'numeric', 'sql STABLE',
     'CiAgV0lUSCByYXcgQVMgKAogICAgU0VMRUNUIFJPVU5EKENPQUxFU0NFKFNVTSgKICAgICAgQ0FTRSBXSEVOIHVwcGVyKENPQUxFU0NFKHBfdGF4X21vZGUsJ0VYQ0xVU0lWRScpKSA9ICdOT05FJyBUSEVOIDAKICAgICAgICAgICBXSEVOIENPQUxFU0NFKHNpLnRheF9yYXRlLDApID4gMCBUSEVOCiAgICAgICAgQ0FTRSBXSEVOIHVwcGVyKENPQUxFU0NFKHBfdGF4X21vZGUsJ0VYQ0xVU0lWRScpKSA9ICdJTkNMVVNJVkUnCiAgICAgICAgICAgICBUSEVOIHNpLmxpbmVfdG90YWwgLSBzaS5saW5lX3RvdGFsIC8gKDEgKyAoc2kudGF4X3JhdGUgLyAxMDAuMCkpCiAgICAgICAgICAgICBFTFNFIHNpLmxpbmVfdG90YWwgKiAoc2kudGF4X3JhdGUgLyAxMDAuMCkKICAgICAgICBFTkQKICAgICAgRUxTRSAwIEVORCksIDApLCAyKSBBUyBnCiAgICBGUk9NIHB1YmxpYy5zYWxlX2l0ZW1zIHNpCiAgICBXSEVSRSBzaS5zYWxlX2lkID0gcF9zYWxlX2lkIEFORCBzaS5kZWxldGVkX2F0IElTIE5VTEwKICApCiAgU0VMRUNUIENBU0UgV0hFTiByYXcuZyA8IDAgT1IgcmF3LmcgPiBDT0FMRVNDRShwX3RvdGFsLCAwKSBUSEVOIDAgRUxTRSByYXcuZyBFTkQKICAgIEZST00gcmF3Owo='),
    ('sales_return_gst_amount(p_return_id text, p_tenant_id uuid, p_tax_mode text, p_total numeric)', 'numeric', 'sql STABLE',
     'CiAgV0lUSCByYXcgQVMgKAogICAgU0VMRUNUIFJPVU5EKENPQUxFU0NFKFNVTSgKICAgICAgQ0FTRSBXSEVOIHVwcGVyKENPQUxFU0NFKHBfdGF4X21vZGUsJ0VYQ0xVU0lWRScpKSA9ICdOT05FJyBUSEVOIDAKICAgICAgICAgICAtLSBUaGUgcmF0ZSBCSUxMRUQgb24gdGhpcyBsaW5lLCByZWNvcmRlZCBhdCB0aGUgdGltZSBvZiByZXR1cm4uCiAgICAgICAgICAgLS0gTm90IHByb2R1Y3RzLiJ0YXhSYXRlIiwgd2hpY2ggaXMgd2hhdGV2ZXIgdGhlIHNsYWIgaGFwcGVucyB0byBiZQogICAgICAgICAgIC0tIHRvZGF5IGFuZCBtYXkgaGF2ZSBjaGFuZ2VkIHNpbmNlIHRoZSBpbnZvaWNlIHdhcyByYWlzZWQuCiAgICAgICAgICAgV0hFTiBDT0FMRVNDRShzaS50YXhfcmF0ZSwwKSA+IDAgVEhFTgogICAgICAgIENBU0UgV0hFTiB1cHBlcihDT0FMRVNDRShwX3RheF9tb2RlLCdFWENMVVNJVkUnKSkgPSAnSU5DTFVTSVZFJwogICAgICAgICAgICAgVEhFTiBzaS5saW5lX3RvdGFsIC0gc2kubGluZV90b3RhbCAvICgxICsgKHNpLnRheF9yYXRlIC8gMTAwLjApKQogICAgICAgICAgICAgRUxTRSBzaS5saW5lX3RvdGFsICogKHNpLnRheF9yYXRlIC8gMTAwLjApCiAgICAgICAgRU5ECiAgICAgIEVMU0UgMCBFTkQpLCAwKSwgMikgQVMgZwogICAgRlJPTSBwdWJsaWMuc2FsZXNfcmV0dXJuX2l0ZW1zIHNpCiAgICBXSEVSRSBzaS5yZXR1cm5faWQgPSBwX3JldHVybl9pZCBBTkQgc2kuZGVsZXRlZF9hdCBJUyBOVUxMCiAgKQogIFNFTEVDVCBDQVNFIFdIRU4gcmF3LmcgPCAwIE9SIHJhdy5nID4gQ09BTEVTQ0UocF90b3RhbCwgMCkgVEhFTiAwIEVMU0UgcmF3LmcgRU5ECiAgICBGUk9NIHJhdzsK')
  ) AS t(sig, ret, attrs, b64) LOOP
    EXECUTE format('CREATE FUNCTION public.%s RETURNS %s LANGUAGE %s AS %L',
                   r.sig, r.ret, r.attrs, convert_from(decode(r.b64, 'base64'), 'UTF8'));
  END LOOP;
END
$deps$;
SQL

$PSQL -1 -f "$HERE/../migrations/20270147_gstr3b_outward_from_bills.sql"
echo "migration applied: 20270147_gstr3b_outward_from_bills.sql"
# The test always ends in RAISE EXCEPTION: ALL OK or the first failure.
OUT=$($PSQL -f "$HERE/gstr3b_outward_test.sql" 2>&1 || true)
echo "$OUT" | sed -n 's/.*ERROR: *//p'
echo "$OUT" | grep -q 'ALL OK' || exit 1
