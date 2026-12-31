#!/bin/sh
# Run purchase_gst_cost_test.sql on a throwaway local Postgres 17, never on
# Supabase.
#
# Builds only the columns the purchase functions touch, installs production's
# exact bodies (supabase/tests/prod_bodies_20261206/, each checked against
# production's md5 of pg_get_functiondef as read on 6 Dec 2026), then:
#   (after the cost test, a GL stage: gl_input_gst_before.sql on production's GL
#   functions, then 20270165, then gl_input_gst_test.sql)
#   1. purchase_gst_before.sql      bills and edits through TODAY's functions,
#                                   the way today's web sends them; the stock
#                                   costs they leave are kept in a table
#   2. applies 20270162 and 20270163
#   3. purchase_gst_cost_test.sql   the same bills and edits through the NEW
#                                   functions, the way the new web and phone
#                                   send them: every cost must equal step 1;
#                                   then the rest of the rules
#
#   supabase/tests/purchase_gst_local.sh
#
# Env: PG_BIN (default Postgres.app 17), PGST_PORT (default 54336).
set -eu
BIN=${PG_BIN:-/Applications/Postgres.app/Contents/Versions/17/bin}
PORT=${PGST_PORT:-54336}
HERE=$(cd "$(dirname "$0")" && pwd)
MIG=${PGST_MIG_DIR:-"$HERE/../migrations"}
BODIES="$HERE/prod_bodies_20261206"
DIR=$(mktemp -d "${TMPDIR:-/tmp}/pgst.XXXXXX")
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
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid
$$;
CREATE TABLE public.users (id text PRIMARY KEY, tenant_id uuid, roles text[]);
-- business_profile and purchases: production's exact columns, defaults and
-- checks (read from production's catalog on 7 Dec 2026), so a column the
-- migrations meet on production is here too.
CREATE TABLE public.business_profile (
  id text NOT NULL,
  name text,
  address text,
  phone text,
  email text,
  website text,
  country text DEFAULT 'India'::text,
  currency text DEFAULT 'INR'::text,
  "currencySymbol" text DEFAULT '₹'::text,
  "taxId" text,
  logo text,
  "lowStockThreshold" numeric DEFAULT 10,
  pan_no text,
  bank_name text,
  account_no text,
  ifsc_code text,
  upi_id text,
  gst_no text DEFAULT ''::text,
  state text DEFAULT ''::text,
  state_code text DEFAULT ''::text,
  logo_url text DEFAULT ''::text,
  invoice_prefix text DEFAULT 'INV'::text,
  invoice_counter integer DEFAULT 1,
  invoice_terms text,
  tenant_id uuid NOT NULL,
  timezone text DEFAULT 'Asia/Kolkata'::text,
  locale text DEFAULT 'en-IN'::text,
  theme text DEFAULT 'signature'::text,
  bill_settings jsonb,
  tax_mode text NOT NULL DEFAULT 'EXCLUSIVE'::text,
  auto_irn_enabled boolean DEFAULT false,
  updated_at timestamp with time zone NOT NULL DEFAULT now(),
  deleted_at timestamp with time zone,
  signature_url text,
  print_settings jsonb,
  block_negative_stock boolean NOT NULL DEFAULT false,
  address_line1 text,
  address_area text,
  address_landmark text,
  address_city text,
  address_pin text,
  CONSTRAINT business_profile_pkey PRIMARY KEY (id),
  CONSTRAINT business_profile_tax_mode_check CHECK ((tax_mode = ANY (ARRAY['INCLUSIVE'::text, 'EXCLUSIVE'::text, 'NONE'::text]))),
  CONSTRAINT business_profile_tenant_id_key UNIQUE (tenant_id));
CREATE TABLE public.suppliers (id text PRIMARY KEY, tenant_id uuid, name text, gstin text, balance numeric DEFAULT 0);
CREATE TABLE public.inventory_locations (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid, type text);
CREATE TABLE public.products (id text PRIMARY KEY, tenant_id uuid, "costPrice" numeric);
CREATE TABLE public.purchases (
  id text NOT NULL,
  business_id uuid,
  quantity numeric DEFAULT 0,
  total_amount numeric DEFAULT 0,
  date text,
  created_at timestamp without time zone DEFAULT now(),
  linked_product_id text,
  supplier_name character varying(255),
  payment_type character varying(10) DEFAULT 'cash'::character varying,
  notes text,
  supplier_id text,
  tenant_id uuid NOT NULL,
  status text DEFAULT 'RECEIVED'::text,
  place_of_supply text,
  billing_address jsonb,
  terms_id text,
  tds_amount numeric(14,2) DEFAULT 0,
  tcs_amount numeric(14,2) DEFAULT 0,
  round_off numeric(6,2) DEFAULT 0,
  updated_at timestamp with time zone NOT NULL DEFAULT now(),
  deleted_at timestamp with time zone,
  paid_amount numeric NOT NULL DEFAULT 0,
  bill_no text,
  bill_id text,
  taxable_amount numeric,
  tax_rate numeric,
  cgst_amount numeric,
  sgst_amount numeric,
  igst_amount numeric,
  itc_eligible boolean,
  supplier_gstin text,
  device_id uuid,
  CONSTRAINT purchases_pkey PRIMARY KEY (id),
  CONSTRAINT purchases_status_check CHECK ((status = ANY (ARRAY['PENDING'::text, 'ORDERED'::text, 'RECEIVED'::text, 'CANCELLED'::text]))),
  CONSTRAINT purchases_tax_figures_sane CHECK ((((tax_rate IS NULL) OR ((tax_rate >= (0)::numeric) AND (tax_rate <= (100)::numeric))) AND ((taxable_amount IS NULL) OR (taxable_amount >= (0)::numeric)) AND ((cgst_amount IS NULL) OR (cgst_amount >= (0)::numeric)) AND ((sgst_amount IS NULL) OR (sgst_amount >= (0)::numeric)) AND ((igst_amount IS NULL) OR (igst_amount >= (0)::numeric)))));
CREATE TABLE public.product_batches (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid, product_id text,
  purchase_id text, supplier_id text, received_date date, unit_cost numeric, qty_received numeric,
  qty_remaining numeric, note text, warehouse_id uuid, updated_at timestamptz);
CREATE TABLE public.sale_batch_consumption (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid,
  sale_id text, batch_id uuid, qty_taken numeric, unit_cost numeric);
CREATE TABLE public.sales (id text PRIMARY KEY, tenant_id uuid, "totalCogs" numeric);

CREATE FUNCTION public.current_tenant_id() RETURNS uuid LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT tenant_id FROM public.users WHERE id = (auth.uid())::text LIMIT 1
$$;
CREATE FUNCTION public.is_global_admin() RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT EXISTS (SELECT 1 FROM public.users WHERE id = (auth.uid())::text AND roles @> ARRAY['GLOBAL_ADMIN']::text[])
$$;
-- is_restoring() exactly as production has it (base64 of pg_get_functiondef).
DO $r$ BEGIN
  EXECUTE convert_from(decode('Q1JFQVRFIE9SIFJFUExBQ0UgRlVOQ1RJT04gcHVibGljLmlzX3Jlc3RvcmluZygpCiBSRVRVUk5TIGJvb2xlYW4KIExBTkdVQUdFIHNxbAogU1RBQkxFCiBTRVQgc2VhcmNoX3BhdGggVE8gJ3B1YmxpYycKQVMgJGZ1bmN0aW9uJAogIFNFTEVDVCBDT0FMRVNDRShjdXJyZW50X3NldHRpbmcoJ2FwcC5yZXN0b3JpbmcnLCB0cnVlKSwgJycpID0gJ29uJwokZnVuY3Rpb24kCg==', 'base64'), 'UTF8');
END $r$;
-- Stand-ins for what the purchase functions call but this test does not
-- measure: stock on hand and the money reconcile.
CREATE FUNCTION public.adjust_inventory_atomic(text, uuid, numeric, text, text, uuid) RETURNS void
  LANGUAGE sql AS $$ SELECT $$;
CREATE FUNCTION public.reconcile_purchase_money(text, uuid, numeric, text, text, text) RETURNS void
  LANGUAGE sql AS $$ SELECT $$;
-- The quantity part of resync_purchase_batch (the product-move part is not
-- exercised here).
CREATE FUNCTION public.resync_purchase_batch(p_purchase_id text, p_tenant_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_qty numeric; v_product text; v_b record;
BEGIN
  SELECT quantity, linked_product_id INTO v_qty, v_product FROM purchases WHERE id = p_purchase_id AND tenant_id = p_tenant_id;
  SELECT * INTO v_b FROM product_batches WHERE purchase_id = p_purchase_id AND tenant_id = p_tenant_id;
  IF v_b.id IS NULL THEN RETURN; END IF;
  UPDATE product_batches SET qty_received = v_qty, qty_remaining = v_qty - (v_b.qty_received - v_b.qty_remaining)
   WHERE id = v_b.id;
  PERFORM recompute_product_cost(p_tenant_id, v_product);
END $$;
SQL

# Production's bodies, with production's headers.
install() { # name, args, returns, volatility
  B=$(base64 < "$BODIES/$1.sql" | tr -d '\n')
  $PSQL -v b="$B" -v sig="public.$1($2)" -v ret="$3" -v vol="$4" <<'SQL'
SELECT format('CREATE FUNCTION %s RETURNS %s LANGUAGE plpgsql %s SECURITY DEFINER SET search_path TO ''public'' AS %L',
              :'sig', :'ret', :'vol', convert_from(decode(:'b', 'base64'), 'UTF8')) AS ddl \gset
:ddl
SQL
}
install recompute_product_cost 'p_tenant_id uuid, p_product_id text' void VOLATILE
install recost_purchase_batches 'p_purchase_id text, p_unit_cost numeric, p_tenant_id uuid' void VOLATILE
install purchase_line_tax_verdict 'p_tenant_id uuid, p_supplier_id text, p_total_amount numeric, p_taxable_amount numeric, p_tax_rate numeric, p_cgst_amount numeric, p_sgst_amount numeric, p_igst_amount numeric, p_itc_eligible boolean, p_supplier_gstin text, OUT has_tax boolean, OUT supplier_gstin text, OUT itc_eligible boolean' record STABLE
install purchases_assign_bill_id '' trigger VOLATILE
install process_purchase 'p_id text, p_product_id text, p_quantity numeric, p_total_amount numeric, p_supplier_id text, p_payment_type text, p_date text, p_notes text, p_user_id text, p_location_id uuid DEFAULT NULL::uuid, p_tenant_id uuid DEFAULT NULL::uuid, p_bill_no text DEFAULT NULL::text, p_paid_amount numeric DEFAULT NULL::numeric, p_taxable_amount numeric DEFAULT NULL::numeric, p_tax_rate numeric DEFAULT NULL::numeric, p_cgst_amount numeric DEFAULT NULL::numeric, p_sgst_amount numeric DEFAULT NULL::numeric, p_igst_amount numeric DEFAULT NULL::numeric, p_itc_eligible boolean DEFAULT NULL::boolean, p_supplier_gstin text DEFAULT NULL::text, p_place_of_supply text DEFAULT NULL::text' void VOLATILE
install edit_purchase 'p_purchase_id text, p_tenant_id uuid, p_product_id text, p_supplier_id text, p_quantity numeric, p_total_amount numeric, p_unit_cost numeric, p_payment_type text, p_date text, p_notes text, p_user_id text, p_account_id text DEFAULT NULL::text, p_taxable_amount numeric DEFAULT NULL::numeric, p_tax_rate numeric DEFAULT NULL::numeric, p_cgst_amount numeric DEFAULT NULL::numeric, p_sgst_amount numeric DEFAULT NULL::numeric, p_igst_amount numeric DEFAULT NULL::numeric, p_itc_eligible boolean DEFAULT NULL::boolean, p_supplier_gstin text DEFAULT NULL::text, p_place_of_supply text DEFAULT NULL::text' void VOLATILE
install edit_purchase_bill 'p_tenant_id uuid, p_bill_id text, p_supplier_id text, p_payment_type text, p_date text, p_bill_no text, p_lines jsonb, p_user_id text DEFAULT NULL::text, p_account_id text DEFAULT NULL::text' jsonb VOLATILE

$PSQL <<'SQL'
CREATE TRIGGER trg_purchases_assign_bill_id BEFORE INSERT ON public.purchases
  FOR EACH ROW EXECUTE FUNCTION public.purchases_assign_bill_id();
REVOKE ALL ON FUNCTION public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text),
  public.edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text),
  public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text),
  public.edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text),
  public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.recompute_product_cost(uuid,text), public.recost_purchase_batches(text,numeric,uuid),
  public.purchase_line_tax_verdict(uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.recompute_product_cost(uuid,text), public.recost_purchase_batches(text,numeric,uuid),
  public.purchase_line_tax_verdict(uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text) TO service_role;
SQL

# The harness is production only if every guarded definition hashes as it does there.
$PSQL -At <<'SQL' > "$DIR/md5.txt"
SELECT p.proname || ' ' || md5(pg_get_functiondef(p.oid)) FROM pg_proc p
 WHERE p.pronamespace = 'public'::regnamespace
   AND p.proname IN ('process_purchase','edit_purchase','edit_purchase_bill','purchase_line_tax_verdict',
                     'recompute_product_cost','recost_purchase_batches','is_restoring')
 ORDER BY 1;
SQL
cat > "$DIR/want.txt" <<'EOF'
edit_purchase 72839ded1200578ea657b2b00d8c77d8
edit_purchase_bill b0d618a04e5043352f1149c6c93656b7
is_restoring 3f9de2eeb72c30a9cd1e013c65703ad8
process_purchase 01c22484b9bc9d16008b1706a7442d30
purchase_line_tax_verdict ee2761e3dd52995fbfbe32f5b1d59e61
recompute_product_cost 53abaabb5019d66ba24ef528b704c147
recost_purchase_batches 4be4d542c1d1cacd498bb73b87d6cd38
EOF
diff "$DIR/want.txt" "$DIR/md5.txt" || { echo "the harness is not production's definitions" >&2; exit 1; }
echo "definitions: production's (7 md5s match)"

$PSQL -f "$HERE/purchase_gst_before.sql"
echo "before: today's functions, today's web"

$PSQL -1 -f "$MIG/20270162_shop_gst_registration_type.sql"
echo "applied: 20270162_shop_gst_registration_type.sql"
$PSQL -1 -f "$MIG/20270163_purchase_bill_total_with_gst.sql"
echo "applied: 20270163_purchase_bill_total_with_gst.sql"
$PSQL -At -c "SELECT 'md5 ' || p.proname || ' ' || md5(pg_get_functiondef(p.oid)) FROM pg_proc p
  WHERE p.pronamespace = 'public'::regnamespace AND p.proname IN ('purchase_line_input_gst', 'purchase_line_stock_amount') ORDER BY 1"

OUT=$($PSQL -f "$HERE/purchase_gst_cost_test.sql" 2>&1 || true)
echo "purchase_gst_cost_test.sql: $(echo "$OUT" | sed -n 's/.*ERROR: *//p' | head -1)"
echo "$OUT" | grep -q 'ALL OK' || { echo "$OUT" | tail -8; exit 1; }

# ── GL stage: purchase journals and 20270165 (Input GST Receivable) ─────────
$PSQL <<'SQL'
CREATE TYPE public.account_type AS ENUM ('ASSET', 'LIABILITY', 'EQUITY', 'REVENUE', 'EXPENSE');
CREATE TYPE public.normal_balance AS ENUM ('DEBIT', 'CREDIT');
CREATE TABLE public.tenants (id uuid PRIMARY KEY, name text);
CREATE TABLE public.gl_accounts (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE, code text NOT NULL, name text NOT NULL,
  type public.account_type NOT NULL, category text NOT NULL, normal_balance public.normal_balance NOT NULL,
  created_at timestamptz DEFAULT now(), updated_at timestamptz DEFAULT now(), UNIQUE (tenant_id, code));
CREATE TABLE public.gl_journals (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE, date timestamptz NOT NULL DEFAULT now(),
  reference_type text NOT NULL, reference_id text, description text, created_at timestamptz DEFAULT now());
CREATE TABLE public.gl_lines (id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  tenant_id uuid NOT NULL REFERENCES public.tenants(id) ON DELETE CASCADE,
  journal_id uuid NOT NULL REFERENCES public.gl_journals(id) ON DELETE CASCADE,
  account_id uuid NOT NULL REFERENCES public.gl_accounts(id) ON DELETE RESTRICT,
  debit numeric(15,2) NOT NULL DEFAULT 0 CHECK (debit >= 0), credit numeric(15,2) NOT NULL DEFAULT 0 CHECK (credit >= 0),
  created_at timestamptz DEFAULT now());
CREATE TABLE public.supplier_payments (id uuid PRIMARY KEY DEFAULT gen_random_uuid(), tenant_id uuid,
  purchase_id text, amount numeric, deleted_at timestamptz);
SQL
for f in gl_account_id gl_txn_date gl_is_credit_purchase gl_drop_source_journal gl_assert_journal_balanced \
         purchase_paid_at_counter seed_tenant_chart_of_accounts gl_post_purchase_row gl_post_purchases; do
  B=$(base64 < "$BODIES/gl/$f.def.sql" | tr -d '\n')
  $PSQL -v b="$B" <<'SQL'
SELECT convert_from(decode(:'b', 'base64'), 'UTF8') AS ddl \gset
:ddl
SQL
done
$PSQL <<'SQL'
CREATE TRIGGER trg_seed_chart_of_accounts AFTER INSERT ON public.tenants
  FOR EACH ROW EXECUTE FUNCTION public.seed_tenant_chart_of_accounts();
CREATE CONSTRAINT TRIGGER trg_gl_assert_balanced AFTER INSERT OR UPDATE OR DELETE ON public.gl_lines
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.gl_assert_journal_balanced();
CREATE TRIGGER trg_gl_purchases AFTER INSERT OR UPDATE OR DELETE ON public.purchases
  FOR EACH ROW EXECUTE FUNCTION public.gl_post_purchases();
REVOKE ALL ON FUNCTION public.gl_post_purchase_row(public.purchases), public.gl_post_purchases(),
  public.seed_tenant_chart_of_accounts() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.gl_post_purchase_row(public.purchases), public.gl_post_purchases(),
  public.seed_tenant_chart_of_accounts() TO service_role;
REVOKE ALL ON FUNCTION public.purchase_paid_at_counter(uuid, text, numeric, numeric, text) FROM PUBLIC;
SQL
$PSQL -At <<'SQL' > "$DIR/gl_md5.txt"
SELECT p.proname || ' ' || md5(pg_get_functiondef(p.oid)) FROM pg_proc p
 WHERE p.pronamespace = 'public'::regnamespace
   AND p.proname IN ('gl_account_id','gl_txn_date','gl_is_credit_purchase','gl_drop_source_journal',
                     'gl_assert_journal_balanced','purchase_paid_at_counter','seed_tenant_chart_of_accounts',
                     'gl_post_purchase_row','gl_post_purchases')
 ORDER BY 1;
SQL
cat > "$DIR/gl_want.txt" <<'EOF2'
gl_account_id ecc11dc4c28da0f97287e8435986835b
gl_assert_journal_balanced a3f38655bdd9203267702efa3634fc72
gl_drop_source_journal babc418d823c477200bd092e58504fd9
gl_is_credit_purchase 2cb42ada6e7f7d112b40dc1c12bffa48
gl_post_purchase_row 0cf522bd2981e027c7cfb12cc50624bb
gl_post_purchases a06d01c580d58ca24a5a26ceb9a2006f
gl_txn_date 87b2c426040dd974f0583d522ef870da
purchase_paid_at_counter 8c57b40b21edd8fdc9c13273769ee7e5
seed_tenant_chart_of_accounts ccb8317b0625615185b738bf7a533ebc
EOF2
diff "$DIR/gl_want.txt" "$DIR/gl_md5.txt" || { echo "the GL harness is not production's definitions" >&2; exit 1; }
echo "GL definitions: production's (9 md5s match)"

$PSQL -1 -f "$HERE/gl_input_gst_before.sql"
echo "GL before: today's journals"
$PSQL -1 -f "$MIG/20270165_input_gst_receivable_account.sql"
echo "applied: 20270165_input_gst_receivable_account.sql"
OUT=$($PSQL -f "$HERE/gl_input_gst_test.sql" 2>&1 || true)
echo "gl_input_gst_test.sql: $(echo "$OUT" | sed -n 's/.*ERROR: *//p' | head -1)"
echo "$OUT" | grep -q 'ALL OK' || { echo "$OUT" | tail -8; exit 1; }
if $PSQL -1 -f "$MIG/20270165_input_gst_receivable_account.sql" >/dev/null 2>&1; then
  echo "20270165 applied twice" >&2; exit 1
fi
echo "20270165 refuses a second run"

# ── ONE rule: stock cost before GST exactly when the GST goes to 1250 ───────
OUT=$($PSQL -f "$HERE/purchase_gst_one_rule_test.sql" 2>&1 || true)
echo "purchase_gst_one_rule_test.sql: $(echo "$OUT" | sed -n 's/.*ERROR: *//p' | head -1)"
echo "$OUT" | grep -q 'ALL OK' || { echo "$OUT" | tail -8; exit 1; }
