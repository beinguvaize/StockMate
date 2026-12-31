#!/bin/sh
# Run gst_from_bills_test.sql (and gstr3b_outward_test.sql again, unchanged)
# on a throwaway local Postgres 17, never on Supabase.
#
# Builds only the columns the GST functions and the tests touch, installs the
# functions they depend on with production's exact bodies (base64 of prosrc,
# 6 Dec 2026, the two old Ask AI bodies included), applies
# 20270147, keeps a copy of that get_gstr3b_outward as get_gstr3b_outward_old
# so the test can compare old and new answers, applies 20270149, then runs:
#   1. gstr3b_outward_test.sql   the 20270147 test, unchanged: same answers
#   2. gst_from_bills_test.sql   inward, GSTR-1, Ask AI, old == new outward
#   3. gstr3b_inward_lists_test.sql  the reminder lists (20270164, applied
#      after 20270149, so 1 and 2 also prove it changed none of their keys)
#
#   supabase/tests/gst_from_bills_local.sh
#
# Env: PG_BIN (default Postgres.app 17), GST_PORT (default 54332).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${GST_PORT:-54332}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG=${GST_MIG_DIR:-"$HERE/../migrations"}
DIR=$(mktemp -d "${TMPDIR:-/tmp}/gstbills.XXXXXX")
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
CREATE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $$
  SELECT COALESCE(NULLIF(current_setting('request.jwt.claim.sub', true), ''),
                  NULLIF(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub')::uuid
$$;
CREATE TABLE public.tenants (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), name text, slug text);
CREATE TABLE public.users (id text PRIMARY KEY, name text, tenant_id uuid, roles text[]);
CREATE TABLE public.business_profile (id text PRIMARY KEY, tenant_id uuid, name text, state text, tax_mode text,
  timezone text, gst_no text, updated_at timestamptz DEFAULT now(), deleted_at timestamptz);
CREATE TABLE public.clients (id text PRIMARY KEY, tenant_id uuid, name text, state text, gstin text, gst_no text,
  deleted_at timestamptz);
CREATE TABLE public.sales (id text PRIMARY KEY, tenant_id uuid, "shopId" text, "customerInfo" jsonb, items jsonb,
  subtotal numeric, discount numeric, tax numeric, "totalAmount" numeric, date text, status text, "paymentStatus" text,
  voided_at timestamptz, deleted_at timestamptz, round_off numeric, place_of_supply text, bill_no text);
CREATE TABLE public.sale_items (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid, sale_id text REFERENCES public.sales(id),
  line_no int, product_id text, product_name text, hsn_code text, unit text, quantity numeric, rate numeric,
  tax_rate numeric DEFAULT 0, cess_rate numeric DEFAULT 0, line_total numeric GENERATED ALWAYS AS (quantity * rate) STORED,
  discount numeric DEFAULT 0, deleted_at timestamptz);
CREATE TABLE public.sales_returns (id text PRIMARY KEY, tenant_id uuid, sale_id text, client_id text, items jsonb,
  total_amount numeric, date date, deleted_at timestamptz);
CREATE TABLE public.sales_return_items (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid,
  return_id text REFERENCES public.sales_returns(id) ON DELETE CASCADE, line_no int, product_id text, product_name text,
  quantity numeric, rate numeric, tax_rate numeric DEFAULT 0, cess_rate numeric DEFAULT 0,
  line_total numeric GENERATED ALWAYS AS (quantity * rate) STORED, deleted_at timestamptz);
CREATE TABLE public.invoices (id text PRIMARY KEY, tenant_id uuid, sale_id text, invoice_number text, grand_total numeric,
  taxable_amount numeric, cgst_amount numeric, sgst_amount numeric, igst_amount numeric, is_interstate boolean,
  place_of_supply text, created_at timestamptz DEFAULT now(), deleted_at timestamptz, items jsonb);
CREATE TABLE public.suppliers (id text PRIMARY KEY, tenant_id uuid, name text, gstin text, deleted_at timestamptz);
CREATE TABLE public.purchases (id text PRIMARY KEY, tenant_id uuid, bill_id text, bill_no text, supplier_id text, supplier_name text,
  supplier_gstin text, total_amount numeric, date text, payment_type text, tax_rate numeric, taxable_amount numeric,
  cgst_amount numeric, sgst_amount numeric, igst_amount numeric, itc_eligible boolean, deleted_at timestamptz);
CREATE TABLE public.purchase_returns (id text PRIMARY KEY, tenant_id uuid, purchase_id text, total_amount numeric,
  date date, deleted_at timestamptz);

DO $deps$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('current_tenant_id()', 'uuid', 'sql STABLE SECURITY DEFINER SET search_path = public',
     'CiAgU0VMRUNUIHRlbmFudF9pZCBGUk9NIHB1YmxpYy51c2VycyBXSEVSRSBpZCA9IChhdXRoLnVpZCgpKTo6dGV4dCBMSU1JVCAxOwo='),
    ('is_global_admin()', 'boolean', 'sql STABLE SECURITY DEFINER SET search_path = public',
     'CiAgU0VMRUNUIEVYSVNUUyAoCiAgICBTRUxFQ1QgMSBGUk9NIHB1YmxpYy51c2VycwogICAgIFdIRVJFIGlkID0gKGF1dGgudWlkKCkpOjp0ZXh0CiAgICAgICBBTkQgcm9sZXMgQD4gQVJSQVlbJ0dMT0JBTF9BRE1JTiddOjp0ZXh0W10KICApOwo='),
    ('is_tenant_admin()', 'boolean', 'sql STABLE SECURITY DEFINER SET search_path = public',
     'CiAgU0VMRUNUIEVYSVNUUyAoCiAgICBTRUxFQ1QgMSBGUk9NIHB1YmxpYy51c2VycwogICAgIFdIRVJFIGlkID0gKGF1dGgudWlkKCkpOjp0ZXh0CiAgICAgICBBTkQgKHJvbGVzIEA+IEFSUkFZWydPV05FUiddOjp0ZXh0W10gT1Igcm9sZXMgQD4gQVJSQVlbJ0dMT0JBTF9BRE1JTiddOjp0ZXh0W10pCiAgKTsK'),
    ('ai_owner_tenant()', 'uuid', 'plpgsql STABLE SET search_path = public',
     'CkRFQ0xBUkUKICB2X3RlbmFudCB1dWlkIDo9IHB1YmxpYy5jdXJyZW50X3RlbmFudF9pZCgpOwpCRUdJTgogIElGIHZfdGVuYW50IElTIE5VTEwgVEhFTgogICAgUkFJU0UgRVhDRVBUSU9OICdObyBzaG9wIGZvciB0aGlzIHVzZXInIFVTSU5HIEVSUkNPREUgPSAnNDI1MDEnOwogIEVORCBJRjsKICBJRiBOT1QgcHVibGljLmlzX3RlbmFudF9hZG1pbigpIFRIRU4KICAgIFJBSVNFIEVYQ0VQVElPTiAnT25seSB0aGUgc2hvcCBvd25lciBjYW4gZG8gdGhpcycgVVNJTkcgRVJSQ09ERSA9ICc0MjUwMSc7CiAgRU5EIElGOwogIFJFVFVSTiB2X3RlbmFudDsKRU5ECg=='),
    ('ai_countable(p_voided_at timestamptz, p_status text, p_payment_status text)', 'boolean', 'sql IMMUTABLE SET search_path = public',
     'CiAgU0VMRUNUIHBfdm9pZGVkX2F0IElTIE5VTEwKICAgICBBTkQgdXBwZXIoQ09BTEVTQ0UocF9zdGF0dXMsICcnKSkgICAgICAgICBOT1QgSU4gKCdWT0lERUQnLCdWT0lEJywnQ0FOQ0VMTEVEJywnRkFJTEVEJywnUkVGVU5ERUQnKQogICAgIEFORCB1cHBlcihDT0FMRVNDRShwX3BheW1lbnRfc3RhdHVzLCAnJykpIE5PVCBJTiAoJ1ZPSURFRCcsJ1ZPSUQnLCdDQU5DRUxMRUQnLCdGQUlMRUQnLCdSRUZVTkRFRCcpCg=='),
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

# The two Ask AI bodies this replaces, as production has them (their repo
# migrations differ in whitespace; the guard in 20270149 checks the md5).
$PSQL <<'SQL'
DO $old$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('ai_gst_input(p_from date, p_to date)',
     'CkRFQ0xBUkUKICB2X3RlbmFudCB1dWlkIDo9IHB1YmxpYy5haV9vd25lcl90ZW5hbnQoKTsKICB2X2hvbWUgICB0ZXh0IDo9IHB1YmxpYy5haV9nc3RfaG9tZV9zdGF0ZSgpOwogIHYgICAgICAgIGpzb25iOwpCRUdJTgogIFdJVEggc3VwIEFTICgKICAgIFNFTEVDVCBzLmlkLCBzLmdzdGluIEZST00gcHVibGljLnN1cHBsaWVycyBzCiAgICAgV0hFUkUgcy50ZW5hbnRfaWQgPSB2X3RlbmFudCBBTkQgcy5kZWxldGVkX2F0IElTIE5VTEwKICApLCBwIEFTICgKICAgIFNFTEVDVCBDT0FMRVNDRShwLnRvdGFsX2Ftb3VudCwgMCk6OmZsb2F0OCBBUyBncm9zcywKICAgICAgICAgICBOVUxMSUYoYnRyaW0ocC5iaWxsX25vKSwgJycpIElTIE5VTEwgQVMgbm9fYmlsbCwKICAgICAgICAgICBzdXAuZ3N0aW4KICAgICAgRlJPTSBwdWJsaWMucHVyY2hhc2VzIHAKICAgICAgTEVGVCBKT0lOIHN1cCBPTiBzdXAuaWQgPSBwLnN1cHBsaWVyX2lkCiAgICAgV0hFUkUgcC50ZW5hbnRfaWQgPSB2X3RlbmFudCBBTkQgcC5kZWxldGVkX2F0IElTIE5VTEwKICAgICAgIEFORCBwLmRhdGUgPj0gcF9mcm9tOjp0ZXh0IEFORCBwLmRhdGUgPD0gcF90bzo6dGV4dAogICksIHIgQVMgKAogICAgU0VMRUNUIGdyb3NzLCBub19iaWxsLAogICAgICAgICAgIGdyb3NzIC8gKDEgKyAxODo6ZmxvYXQ4IC8gMTAwKSBBUyB0YXhhYmxlLAogICAgICAgICAgIGdyb3NzIC0gZ3Jvc3MgLyAoMSArIDE4OjpmbG9hdDggLyAxMDApIEFTIHRheCwKICAgICAgICAgICBDT0FMRVNDRShnc3RpbiwgJycpIDw+ICcnIEFORCBsZWZ0KGdzdGluLCAyKSA8PiB2X2hvbWUgQVMgaW50ZXIsCiAgICAgICAgICAgQ09BTEVTQ0UodXBwZXIocmVnZXhwX3JlcGxhY2UoYnRyaW0oZ3N0aW4pLCAnXHMnLCAnJywgJ2cnKSkKICAgICAgICAgICAgICAgICAgICB+ICdeWzAtOV17Mn1bQS1aXXs1fVswLTldezR9W0EtWl1bMC05QS1aXVpbMC05QS1aXSQnLCBmYWxzZSkgQVMgdmFsaWRfZ3N0aW4KICAgICAgRlJPTSBwCiAgKSwgeCBBUyAoCiAgICBTRUxFQ1Qgci4qLAogICAgICAgICAgIGZsb29yKGdyb3NzICogMTAwICsgMC41KSAvIDEwMCAgIEFTIGdyb3NzMiwKICAgICAgICAgICBmbG9vcih0YXhhYmxlICogMTAwICsgMC41KSAvIDEwMCBBUyB0YXhhYmxlMiwKICAgICAgICAgICBDQVNFIFdIRU4gaW50ZXIgVEhFTiAwIEVMU0UgZmxvb3IodGF4IC8gMiAqIDEwMCArIDAuNSkgLyAxMDAgRU5EIEFTIGNnc3QsCiAgICAgICAgICAgQ0FTRSBXSEVOIGludGVyIFRIRU4gMCBFTFNFIGZsb29yKHRheCAvIDIgKiAxMDAgKyAwLjUpIC8gMTAwIEVORCBBUyBzZ3N0LAogICAgICAgICAgIENBU0UgV0hFTiBpbnRlciBUSEVOIGZsb29yKHRheCAqIDEwMCArIDAuNSkgLyAxMDAgRUxTRSAwIEVORCAgICAgQVMgaWdzdAogICAgICBGUk9NIHIKICApLCB5IEFTICgKICAgIFNFTEVDVCB4LiosIGNnc3QgKyBzZ3N0ICsgaWdzdCBBUyBnc3QsIChub19iaWxsIE9SIE5PVCB2YWxpZF9nc3RpbikgQVMgZG91YnQgRlJPTSB4CiAgKQogIFNFTEVDVCBqc29uYl9idWlsZF9vYmplY3QoCiAgICAncGVyaW9kX2Zyb20nLCBwX2Zyb20sICdwZXJpb2RfdG8nLCBwX3RvLCAnYXNfb2YnLCBub3coKSwKICAgICdhc3N1bWVkX3JhdGUnLCAxOCwKICAgICdiaWxsX2NvdW50JywgQ09VTlQoKiksCiAgICAnaW52b2ljZV92YWx1ZScsIFJPVU5EKENPQUxFU0NFKFNVTShncm9zczIpLCAwKTo6bnVtZXJpYywgMiksCiAgICAndGF4YWJsZV92YWx1ZScsIFJPVU5EKENPQUxFU0NFKFNVTSh0YXhhYmxlMiksIDApOjpudW1lcmljLCAyKSwKICAgICdjZ3N0JywgUk9VTkQoQ09BTEVTQ0UoU1VNKGNnc3QpLCAwKTo6bnVtZXJpYywgMiksCiAgICAnc2dzdCcsIFJPVU5EKENPQUxFU0NFKFNVTShzZ3N0KSwgMCk6Om51bWVyaWMsIDIpLAogICAgJ2lnc3QnLCBST1VORChDT0FMRVNDRShTVU0oaWdzdCksIDApOjpudW1lcmljLCAyKSwKICAgICdpbnB1dF9nc3QnLCBST1VORCgoQ09BTEVTQ0UoU1VNKGNnc3QpLCAwKSArIENPQUxFU0NFKFNVTShzZ3N0KSwgMCkgKyBDT0FMRVNDRShTVU0oaWdzdCksIDApKTo6bnVtZXJpYywgMiksCiAgICAnbm9fZ3N0aW5fYmlsbHMnLCBDT1VOVCgqKSBGSUxURVIgKFdIRVJFIE5PVCB2YWxpZF9nc3RpbiksCiAgICAnbm9fZ3N0aW5fZ3N0JywgUk9VTkQoQ09BTEVTQ0UoU1VNKGdzdCkgRklMVEVSIChXSEVSRSBOT1QgdmFsaWRfZ3N0aW4pLCAwKTo6bnVtZXJpYywgMiksCiAgICAnbm9fYmlsbF9ub19iaWxscycsIENPVU5UKCopIEZJTFRFUiAoV0hFUkUgbm9fYmlsbCksCiAgICAnbm9fYmlsbF9ub19nc3QnLCBST1VORChDT0FMRVNDRShTVU0oZ3N0KSBGSUxURVIgKFdIRVJFIG5vX2JpbGwpLCAwKTo6bnVtZXJpYywgMiksCiAgICAnaW5fZG91YnRfYmlsbHMnLCBDT1VOVCgqKSBGSUxURVIgKFdIRVJFIGRvdWJ0KSwKICAgICdpbl9kb3VidF9nc3QnLCBST1VORChDT0FMRVNDRShTVU0oZ3N0KSBGSUxURVIgKFdIRVJFIGRvdWJ0KSwgMCk6Om51bWVyaWMsIDIpLAogICAgJ2dzdHIzYl9pdGMnLCBST1VORCgoMiAqIGZsb29yKENPQUxFU0NFKFNVTSh0YXggLyAyKSBGSUxURVIgKFdIRVJFIHZhbGlkX2dzdGluKSwgMCkgKiAxMDAgKyAwLjUpIC8gMTAwKTo6bnVtZXJpYywgMikpCiAgICBJTlRPIHYKICAgIEZST00geTsKICBSRVRVUk4gdjsKRU5ECg=='),
    ('ai_gst_screen_check(p_from date, p_to date)',
     'CkRFQ0xBUkUKICB2X3RlbmFudCB1dWlkIDo9IHB1YmxpYy5haV9vd25lcl90ZW5hbnQoKTsKICB2X21vZGUgICB0ZXh0OwogIHZfbGluZV90YXggZmxvYXQ4OyB2X2xpbmVfdGF4YWJsZSBmbG9hdDg7CiAgdl9iaWxscyAgbnVtZXJpYzsgIHZfYm9va3NfZ3N0IG51bWVyaWM7ICB2X2NvdW50IGludDsKQkVHSU4KICBTRUxFQ1QgQ09BTEVTQ0UoYnAudGF4X21vZGUsICdFWENMVVNJVkUnKSBJTlRPIHZfbW9kZQogICAgRlJPTSBwdWJsaWMuYnVzaW5lc3NfcHJvZmlsZSBicCBXSEVSRSBicC50ZW5hbnRfaWQgPSB2X3RlbmFudCBBTkQgYnAuZGVsZXRlZF9hdCBJUyBOVUxMIExJTUlUIDE7CgogIFdJVEggcyBBUyAoCiAgICBTRUxFQ1Qgcy5pZCwgcy4idG90YWxBbW91bnQiIEFTIHRvdGFsLCBzLml0ZW1zCiAgICAgIEZST00gcHVibGljLnNhbGVzIHMKICAgICBXSEVSRSBzLnRlbmFudF9pZCA9IHZfdGVuYW50IEFORCBzLmRlbGV0ZWRfYXQgSVMgTlVMTAogICAgICAgQU5EIHB1YmxpYy5haV9jb3VudGFibGUocy52b2lkZWRfYXQsIHMuc3RhdHVzLCBzLiJwYXltZW50U3RhdHVzIikKICAgICAgIEFORCBzLmRhdGU6OmRhdGUgQkVUV0VFTiBwX2Zyb20gQU5EIHBfdG8KICApLCBsIEFTICgKICAgIFNFTEVDVCBzLmlkLAogICAgICAgICAgIENPQUxFU0NFKE5VTExJRihDT0FMRVNDRShpdC0+PidxdHknLCBpdC0+PidxdWFudGl0eScpLCAnJyk6OmZsb2F0OCwgMSkgICAgICAgICAgICAgICAgICAgIEFTIHEsCiAgICAgICAgICAgQ09BTEVTQ0UoTlVMTElGKENPQUxFU0NFKGl0LT4+J3JhdGUnLCBpdC0+PidzZWxsaW5nUHJpY2UnLCBpdC0+PidwcmljZScpLCAnJyk6OmZsb2F0OCwgMCkgQVMgciwKICAgICAgICAgICBDT0FMRVNDRShOVUxMSUYoaXQtPj4nZGlzY291bnQnLCAnJyk6OmZsb2F0OCwgMCkgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgICBBUyBkLAogICAgICAgICAgIENPQUxFU0NFKE5VTExJRihDT0FMRVNDRShpdC0+Pid0YXhSYXRlJywgaXQtPj4ndGF4X3JhdGUnKSwgJycpOjpmbG9hdDgsIDE4KSAgICAgICAgICAgICAgIEFTIHQKICAgICAgRlJPTSBzIENST1NTIEpPSU4gTEFURVJBTCBqc29uYl9hcnJheV9lbGVtZW50cyhDQVNFIFdIRU4ganNvbmJfdHlwZW9mKHMuaXRlbXMpID0gJ2FycmF5JyBUSEVOIHMuaXRlbXMgRUxTRSAnW10nOjpqc29uYiBFTkQpIGl0CiAgKSwgcGVyIEFTICgKICAgIFNFTEVDVCBmbG9vcihTVU0oKHEgKiByIC0gZCkgKiB0IC8gMTAwIC8gMikgKiAxMDAgKyAwLjUpIC8gMTAwIEFTIGhhbGYsIFNVTShxICogciAtIGQpIEFTIHRheGFibGUKICAgICAgRlJPTSBsIEdST1VQIEJZIGlkLCB0CiAgKQogIFNFTEVDVCAoU0VMRUNUIENPQUxFU0NFKFNVTShoYWxmKSwgMCkgKiAyIEZST00gcGVyKSwKICAgICAgICAgKFNFTEVDVCBDT0FMRVNDRShTVU0odGF4YWJsZSksIDApIEZST00gcGVyKSwKICAgICAgICAgKFNFTEVDVCBDT0FMRVNDRShTVU0odG90YWwpLCAwKSBGUk9NIHMpLAogICAgICAgICAoU0VMRUNUIENPQUxFU0NFKFNVTShwdWJsaWMuc2FsZV9nc3RfYW1vdW50KHMuaWQsIENPQUxFU0NFKHZfbW9kZSwgJ0VYQ0xVU0lWRScpLCBzLnRvdGFsKSksIDApIEZST00gcyksCiAgICAgICAgIChTRUxFQ1QgQ09VTlQoKikgRlJPTSBzKQogICAgSU5UTyB2X2xpbmVfdGF4LCB2X2xpbmVfdGF4YWJsZSwgdl9iaWxscywgdl9ib29rc19nc3QsIHZfY291bnQ7CgogIFJFVFVSTiBqc29uYl9idWlsZF9vYmplY3QoCiAgICAncGVyaW9kX2Zyb20nLCBwX2Zyb20sICdwZXJpb2RfdG8nLCBwX3RvLCAnYXNfb2YnLCBub3coKSwKICAgICdzY3JlZW5fZ3N0JywgUk9VTkQodl9saW5lX3RheDo6bnVtZXJpYywgMiksCiAgICAnYm9va3NfZ3N0JywgUk9VTkQodl9ib29rc19nc3QsIDIpLAogICAgJ2xpbmVfdGF4YWJsZScsIFJPVU5EKHZfbGluZV90YXhhYmxlOjpudW1lcmljLCAyKSwKICAgICdiaWxsX3JvdW5kaW5nJywgUk9VTkQodl9iaWxscyAtIHZfbGluZV90YXhhYmxlOjpudW1lcmljIC0gdl9ib29rc19nc3QsIDIpLAogICAgJ2JpbGxfY291bnQnLCB2X2NvdW50KTsKRU5ECg==')
  ) AS t(sig, b64) LOOP
    EXECUTE format('CREATE FUNCTION public.%s RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = public AS %L',
                   r.sig, convert_from(decode(r.b64, 'base64'), 'UTF8'));
  END LOOP;
END
$old$;
GRANT EXECUTE ON FUNCTION public.ai_gst_input(date,date), public.ai_gst_screen_check(date,date) TO authenticated;
SQL

$PSQL -1 -f "$MIG/20270147_gstr3b_outward_from_bills.sql"
echo "applied: 20270147_gstr3b_outward_from_bills.sql"
# The 20270147 answer, kept to compare with the new one.
$PSQL -c "DO \$\$ BEGIN EXECUTE replace(pg_get_functiondef('public.get_gstr3b_outward(uuid,date,date)'::regprocedure),
  'public.get_gstr3b_outward(', 'public.get_gstr3b_outward_old('); END \$\$;"
$PSQL -1 -f "$MIG/20270149_gst_inward_and_gstr1_from_bills.sql"
echo "applied: 20270149_gst_inward_and_gstr1_from_bills.sql"
# 20270164 only adds keys: the 20270149 test below runs after it and must
# still pass unchanged.
$PSQL -1 -f "$MIG/20270164_gstr3b_inward_reminder_lists.sql"
echo "applied: 20270164_gstr3b_inward_reminder_lists.sql"

FAIL=0
for T in gstr3b_outward_test.sql gst_from_bills_test.sql gstr3b_inward_lists_test.sql; do
  # Each test always ends in RAISE EXCEPTION: ALL OK or the first failure.
  OUT=$($PSQL -f "$HERE/$T" 2>&1 || true)
  echo "$T: $(echo "$OUT" | sed -n 's/.*ERROR: *//p' | head -1)"
  echo "$OUT" | grep -q 'ALL OK' || { FAIL=1; echo "$OUT" | tail -5; }
done
exit $FAIL
