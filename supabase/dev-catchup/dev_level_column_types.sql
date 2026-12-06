-- ============================================================================
-- DEV-ONLY CATCH-UP: level public column definitions on DEV to PRODUCTION
-- ============================================================================
--
-- THIS IS NOT A PRODUCTION MIGRATION. It does not belong in
-- supabase/migrations and must never run on production
-- (lmviftlynuhopzmvaxeu). It is for the dev project (tiywdsbaymrnqmlkxupj)
-- only, and section 0 makes it refuse to run anywhere that looks like
-- production.
--
-- Prepared 6 Dec 2026 from read-only catalog reads of both projects.
-- APPLIED to DEV (tiywdsbaymrnqmlkxupj) on 6 Dec 2026, owner-approved, with
-- exactly two fixes switched on for that run: date_timestamp_text_to_ist_date
-- and sales_source_app_null_to_web (the flags stay false in this file).
-- Afterwards all 1,810 columns present on both projects matched production,
-- and the row counts of the 44 tables were unchanged. Never applied to
-- production.
--
-- What it does
--   For every column in schema public that exists on BOTH projects and
--   differs in type (format_type, precision included), NOT NULL or default,
--   dev is changed to production's definition. The expected (production)
--   definitions are pinned in section 2: 213 columns in 44 tables.
--   A column that already matches is skipped, so the file can be run again.
--
-- What it does NOT touch (left as they are, listed in the branch report)
--   - tables and columns that exist only on dev;
--   - columns that exist only on production (client_payments.for_bills
--     arrives with migration 20270132).
--
-- Data safety
--   Section 4 counts, before anything changes, every row that would not fit
--   its new definition: text that is not a date or not JSON, numbers that
--   would be rounded or overflow the new precision, NULLs where NOT NULL is
--   added. If any are found it raises one error that names each
--   table.column and its count, and nothing changes. A stated fix exists for
--   some cases; each is OFF by default in section 1 and runs only if the
--   owner switches it on. No fix uses UPDATE: fixes are USING expressions of
--   ALTER COLUMN TYPE, so no row trigger fires (no ledger repost, no
--   app.restoring interplay) and trigger behaviour is unchanged.
--
-- Dependents
--   Indexes, primary keys, unique/check/foreign-key constraints on a retyped
--   column are rebuilt by ALTER COLUMN TYPE itself, with the same names and
--   definitions. A trigger that names a retyped column (UPDATE OF, WHEN)
--   blocks ALTER COLUMN TYPE, so section 5 saves its exact definition
--   (pg_get_triggerdef), enabled state and comment from the catalog, drops
--   it, and section 7 recreates it and checks it came back identical.
--   Views, materialized views, policies and generated columns that use a
--   retyped column are not recreated by this file: section 4 refuses to run
--   if any exist. On 6 Dec 2026 dev had none; the one trigger was
--   trg_purchase_returns_amount_owed (UPDATE OF total_amount).
--   Functions are not touched. The dev functions that name the retyped
--   date/uuid columns were read: they write current_date / gen_random_uuid(),
--   which assign cleanly to the production types.
--
-- How the fixes behave when switched on (section 1)
--   date_blank_to_null              blank text in a text->date column becomes
--                                   NULL (refused anyway where production
--                                   has NOT NULL).
--   date_timestamp_text_to_ist_date ISO timestamp text ('2026-06-09 13:00:13
--                                   +00', '2026-06-09T13:00:13Z') becomes its
--                                   calendar date in Asia/Kolkata. Text with
--                                   no offset is read as UTC (session
--                                   TimeZone is set to UTC below). Any other
--                                   non-ISO text is always refused.
--   json_blank_to_null              blank text in a text->jsonb column -> NULL.
--   json_plain_text_to_json_string  non-JSON text -> a JSON string holding
--                                   the same text (to_jsonb(text)).
--   numeric_round_to_new_scale      values with more decimals than the new
--                                   scale are rounded half away from zero
--                                   (what the cast does). Overflow is always
--                                   refused.
--   sales_source_app_null_to_web    NULL sales.source_app -> 'WEB'
--                                   (production's default) as the column
--                                   gains NOT NULL.
--   Found on dev, 6 Dec 2026 (read-only counts):
--     estimates.date        2 rows hold timestamp text (written by the old
--                           now() default); both fall on the same IST date
--                           as the text's own date -> date_timestamp_text_to_ist_date.
--     sales.source_app      17 NULL rows -> sales_source_app_null_to_web.
--   Every other column: no row fails. So, as delivered, section 4 STOPS on
--   those two until the owner approves the two fixes.
--
-- Production marker (section 0)
--   current_database() is 'postgres' on both projects, and every production
--   table also exists on dev, so neither works. The file refuses to run if:
--     a) public.tenants holds the row fd4927bf-c084-4bed-ba13-d30e650da6f3
--        (FUTURE DISPO, a real shop that exists only on production; dev has
--        no such row), or
--     b) public.tills is missing (a dev-only table today). This one fails
--        closed: if dev ever loses tills the file refuses, and if
--        production ever gains tills marker (a) still stops it.
--
-- Running: one transaction (BEGIN ... COMMIT below). If any step raises,
-- everything is rolled back.
-- ============================================================================

BEGIN;

SET LOCAL lock_timeout = '15s';
SET LOCAL TimeZone = 'UTC';
SET LOCAL DateStyle = 'ISO, YMD';

-- ----------------------------------------------------------------------------
-- 0. Refuse to run on production
-- ----------------------------------------------------------------------------
DO $guard$
BEGIN
  IF to_regclass('public.tenants') IS NULL THEN
    RAISE EXCEPTION 'dev_level_column_types: public.tenants not found; this is not the bookledger dev database';
  END IF;
  IF EXISTS (SELECT 1 FROM public.tenants
              WHERE id = 'fd4927bf-c084-4bed-ba13-d30e650da6f3'::uuid) THEN
    RAISE EXCEPTION 'dev_level_column_types: production marker found (FUTURE DISPO tenant). This file is DEV-ONLY. Nothing changed.';
  END IF;
  IF to_regclass('public.tills') IS NULL THEN
    RAISE EXCEPTION 'dev_level_column_types: dev marker public.tills not found; refusing to run. Nothing changed.';
  END IF;
END
$guard$;

-- ----------------------------------------------------------------------------
-- 1. Optional fixes: ALL OFF. The owner approves one by changing its false
--    to true. Nothing else in the file needs editing.
-- ----------------------------------------------------------------------------
CREATE TEMP TABLE _lvl_fix (
  name    text PRIMARY KEY,
  enabled boolean NOT NULL
) ON COMMIT DROP;

INSERT INTO _lvl_fix (name, enabled) VALUES
  ('date_blank_to_null',              false),
  ('date_timestamp_text_to_ist_date', false),
  ('json_blank_to_null',              false),
  ('json_plain_text_to_json_string',  false),
  ('numeric_round_to_new_scale',      false),
  ('sales_source_app_null_to_web',    false);

-- ----------------------------------------------------------------------------
-- 2. Expected definitions: production, read 6 Dec 2026.
--    (table, column, format_type, NOT NULL, pg_get_expr of the default)
-- ----------------------------------------------------------------------------
CREATE TEMP TABLE _lvl_spec (
  tbl     text    NOT NULL,
  col     text    NOT NULL,
  typ     text    NOT NULL,
  want_nn boolean NOT NULL,
  dflt    text,
  PRIMARY KEY (tbl, col)
) ON COMMIT DROP;

INSERT INTO _lvl_spec (tbl, col, typ, want_nn, dflt) VALUES
  ('bank_accounts', 'account_name', 'text', true, NULL),
  ('bank_accounts', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('bank_accounts', 'current_balance', 'numeric(14,2)', false, '0'),
  ('bank_accounts', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('bank_accounts', 'is_default', 'boolean', false, 'false'),
  ('bank_accounts', 'opening_balance', 'numeric(14,2)', false, '0'),
  ('bank_accounts', 'updated_at', 'timestamp with time zone', false, 'now()'),
  ('bank_transactions', 'amount', 'numeric(14,2)', true, NULL),
  ('bank_transactions', 'balance_after', 'numeric(14,2)', false, NULL),
  ('bank_transactions', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('bank_transactions', 'date', 'date', true, 'CURRENT_DATE'),
  ('bank_transactions', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('business_profile', 'country', 'text', false, '''India''::text'),
  ('business_profile', 'currency', 'text', false, '''INR''::text'),
  ('business_profile', 'currencySymbol', 'text', false, U&'''\20B9''::text'),
  ('business_profile', 'locale', 'text', false, '''en-IN''::text'),
  ('business_profile', 'timezone', 'text', false, '''Asia/Kolkata''::text'),
  ('cheques', 'amount', 'numeric(14,2)', true, NULL),
  ('cheques', 'cheque_number', 'text', true, NULL),
  ('cheques', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('cheques', 'date', 'date', true, NULL),
  ('cheques', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('cheques', 'status', 'text', false, '''pending''::text'),
  ('cheques', 'updated_at', 'timestamp with time zone', false, 'now()'),
  ('client_payments', 'payment_method', 'text', false, '''CASH''::text'),
  ('day_book', 'physical_cash', 'numeric(12,2)', false, NULL),
  ('day_book', 'variance', 'numeric(12,2)', false, NULL),
  ('delivery_challan_items', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('delivery_challan_items', 'product_name', 'text', true, NULL),
  ('delivery_challan_items', 'quantity', 'numeric(14,3)', true, '1'),
  ('delivery_challan_items', 'tenant_id', 'uuid', true, NULL),
  ('delivery_challan_items', 'unit', 'text', false, NULL),
  ('delivery_challans', 'challan_number', 'text', true, NULL),
  ('delivery_challans', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('delivery_challans', 'date', 'date', true, 'CURRENT_DATE'),
  ('delivery_challans', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('delivery_challans', 'shipping_address', 'jsonb', false, NULL),
  ('delivery_challans', 'status', 'text', false, '''draft''::text'),
  ('delivery_challans', 'updated_at', 'timestamp with time zone', false, 'now()'),
  ('estimate_items', 'discount_pct', 'numeric(5,2)', false, '0'),
  ('estimate_items', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('estimate_items', 'product_name', 'text', true, NULL),
  ('estimate_items', 'quantity', 'numeric(14,3)', true, '1'),
  ('estimate_items', 'tax_amount', 'numeric(14,2)', false, '0'),
  ('estimate_items', 'tax_rate', 'numeric(5,2)', false, '0'),
  ('estimate_items', 'tenant_id', 'uuid', true, NULL),
  ('estimate_items', 'total_amount', 'numeric(14,2)', true, '0'),
  ('estimate_items', 'unit', 'text', false, NULL),
  ('estimate_items', 'unit_price', 'numeric(14,2)', true, '0'),
  ('estimates', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('estimates', 'date', 'date', false, 'now()'),
  ('estimates', 'discount_amount', 'numeric(14,2)', false, '0'),
  ('estimates', 'estimate_number', 'text', true, NULL),
  ('estimates', 'expiry_date', 'date', false, NULL),
  ('estimates', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('estimates', 'status', 'text', false, '''draft''::text'),
  ('estimates', 'subtotal', 'numeric(14,2)', false, '0'),
  ('estimates', 'tax_amount', 'numeric(14,2)', false, '0'),
  ('estimates', 'total_amount', 'numeric(14,2)', false, '0'),
  ('estimates', 'updated_at', 'timestamp with time zone', false, 'now()'),
  ('expenses', 'exclude_from_pl', 'boolean', false, 'false'),
  ('invoices', 'delivery_required', 'boolean', false, 'false'),
  ('invoices', 'delivery_status', 'text', false, '''PENDING''::text'),
  ('item_units', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('item_units', 'symbol', 'text', true, NULL),
  ('linked_payments', 'amount', 'numeric(14,2)', true, NULL),
  ('linked_payments', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('linked_payments', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('linked_payments', 'payment_id', 'text', true, NULL),
  ('linked_payments', 'payment_type', 'text', true, NULL),
  ('linked_payments', 'reference_id', 'text', true, NULL),
  ('linked_payments', 'reference_type', 'text', true, NULL),
  ('loan_accounts', 'account_name', 'text', true, NULL),
  ('loan_accounts', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('loan_accounts', 'emi_amount', 'numeric(14,2)', false, NULL),
  ('loan_accounts', 'end_date', 'date', false, NULL),
  ('loan_accounts', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('loan_accounts', 'interest_rate', 'numeric(6,3)', false, '0'),
  ('loan_accounts', 'outstanding_amount', 'numeric(14,2)', false, NULL),
  ('loan_accounts', 'principal_amount', 'numeric(14,2)', true, NULL),
  ('loan_accounts', 'start_date', 'date', false, NULL),
  ('loan_accounts', 'updated_at', 'timestamp with time zone', false, 'now()'),
  ('loan_transactions', 'amount', 'numeric(14,2)', true, NULL),
  ('loan_transactions', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('loan_transactions', 'date', 'date', true, 'CURRENT_DATE'),
  ('loan_transactions', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('loan_transactions', 'loan_id', 'text', true, NULL),
  ('loyalty_config', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('loyalty_config', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('loyalty_config', 'points_per_rupee', 'numeric(8,4)', false, '1'),
  ('loyalty_config', 'rupee_per_point', 'numeric(8,4)', false, '0.1'),
  ('loyalty_config', 'updated_at', 'timestamp with time zone', false, 'now()'),
  ('loyalty_transactions', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('loyalty_transactions', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('loyalty_transactions', 'points', 'integer', true, NULL),
  ('orders', 'discount', 'numeric', true, '0'),
  ('orders', 'grand_total', 'numeric', true, '0'),
  ('orders', 'subtotal', 'numeric', true, '0'),
  ('party_price_lists', 'client_id', 'text', false, NULL),
  ('party_price_lists', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('party_price_lists', 'discount_pct', 'numeric(5,2)', false, '0'),
  ('party_price_lists', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('party_price_lists', 'price', 'numeric(14,2)', true, NULL),
  ('party_price_lists', 'updated_at', 'timestamp with time zone', false, 'now()'),
  ('payment_terms', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('payment_terms', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('payment_terms', 'tenant_id', 'uuid', false, NULL),
  ('payment_terms', 'term_name', 'text', true, NULL),
  ('payroll', 'id', 'text', true, 'gen_random_uuid()'),
  ('price_lists', 'price', 'numeric', true, NULL),
  ('product_batches', 'manufacturing_date', 'date', false, NULL),
  ('product_batches', 'updated_at', 'timestamp with time zone', true, 'now()'),
  ('products', 'conversion_rate', 'numeric(14,6)', false, '1'),
  ('products', 'max_stock', 'numeric(14,3)', false, NULL),
  ('products', 'min_margin', 'numeric', true, '0'),
  ('products', 'min_stock', 'numeric(14,3)', false, '0'),
  ('products', 'reorder_qty', 'numeric(14,3)', false, NULL),
  ('products', 'tenant_id', 'uuid', true, '''a0000000-0000-0000-0000-000000000001''::uuid'),
  ('purchase_order_items', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('purchase_order_items', 'order_id', 'text', true, NULL),
  ('purchase_order_items', 'product_name', 'text', true, NULL),
  ('purchase_order_items', 'quantity', 'numeric(14,3)', true, '1'),
  ('purchase_order_items', 'tax_rate', 'numeric(5,2)', false, '0'),
  ('purchase_order_items', 'tenant_id', 'uuid', true, NULL),
  ('purchase_order_items', 'total_amount', 'numeric(14,2)', true, '0'),
  ('purchase_order_items', 'unit', 'text', false, NULL),
  ('purchase_order_items', 'unit_price', 'numeric(14,2)', true, '0'),
  ('purchase_orders', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('purchase_orders', 'date', 'date', true, 'CURRENT_DATE'),
  ('purchase_orders', 'expected_date', 'date', false, NULL),
  ('purchase_orders', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('purchase_orders', 'order_number', 'text', true, NULL),
  ('purchase_orders', 'status', 'text', false, '''pending''::text'),
  ('purchase_orders', 'subtotal', 'numeric(14,2)', false, '0'),
  ('purchase_orders', 'tax_amount', 'numeric(14,2)', false, '0'),
  ('purchase_orders', 'total_amount', 'numeric(14,2)', false, '0'),
  ('purchase_orders', 'updated_at', 'timestamp with time zone', false, 'now()'),
  ('purchase_returns', 'quantity', 'numeric(14,4)', true, '0'),
  ('purchase_returns', 'total_amount', 'numeric(14,2)', true, '0'),
  ('purchase_returns', 'unit_price', 'numeric(14,4)', false, NULL),
  ('route_stops', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('route_stops', 'id', 'text', true, NULL),
  ('route_stops', 'route_id', 'text', true, NULL),
  ('route_stops', 'sequence', 'integer', false, '0'),
  ('route_stops', 'status', 'text', false, '''PENDING''::text'),
  ('sale_order_items', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('sale_order_items', 'product_name', 'text', true, NULL),
  ('sale_order_items', 'quantity', 'numeric(14,3)', true, '1'),
  ('sale_order_items', 'tax_rate', 'numeric(5,2)', false, '0'),
  ('sale_order_items', 'tenant_id', 'uuid', true, NULL),
  ('sale_order_items', 'total_amount', 'numeric(14,2)', true, '0'),
  ('sale_order_items', 'unit', 'text', false, NULL),
  ('sale_order_items', 'unit_price', 'numeric(14,2)', true, '0'),
  ('sale_orders', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('sale_orders', 'date', 'date', true, 'CURRENT_DATE'),
  ('sale_orders', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('sale_orders', 'order_number', 'text', true, NULL),
  ('sale_orders', 'status', 'text', false, '''pending''::text'),
  ('sale_orders', 'subtotal', 'numeric(14,2)', false, '0'),
  ('sale_orders', 'tax_amount', 'numeric(14,2)', false, '0'),
  ('sale_orders', 'total_amount', 'numeric(14,2)', false, '0'),
  ('sale_orders', 'updated_at', 'timestamp with time zone', false, 'now()'),
  ('sales', 'receipt_paid', 'numeric', false, '0'),
  ('sales', 'sale_type', 'text', false, '''POS''::text'),
  ('sales', 'source_app', 'text', true, '''WEB''::text'),
  ('sales_returns', 'total_amount', 'numeric(14,2)', true, '0'),
  ('serial_numbers', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('serial_numbers', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('serial_numbers', 'serial_number', 'text', true, NULL),
  ('serial_numbers', 'status', 'text', false, '''in_stock''::text'),
  ('serial_numbers', 'updated_at', 'timestamp with time zone', false, 'now()'),
  ('service_reminders', 'client_id', 'text', false, NULL),
  ('service_reminders', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('service_reminders', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('service_reminders', 'reminder_date', 'date', true, NULL),
  ('service_reminders', 'status', 'text', false, '''pending''::text'),
  ('service_reminders', 'title', 'text', true, NULL),
  ('service_reminders', 'updated_at', 'timestamp with time zone', false, 'now()'),
  ('stock_transfer_items', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('stock_transfer_items', 'quantity', 'numeric(14,3)', true, NULL),
  ('stock_transfer_items', 'tenant_id', 'uuid', true, NULL),
  ('stock_transfer_items', 'unit', 'text', false, NULL),
  ('stock_transfers', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('stock_transfers', 'date', 'date', true, 'CURRENT_DATE'),
  ('stock_transfers', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('stock_transfers', 'status', 'text', false, '''draft''::text'),
  ('supplier_payments', 'amount', 'numeric(14,2)', true, NULL),
  ('tax_rates', 'cess', 'numeric(6,3)', false, '0'),
  ('tax_rates', 'cgst', 'numeric(6,3)', false, NULL),
  ('tax_rates', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('tax_rates', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('tax_rates', 'igst', 'numeric(6,3)', false, NULL),
  ('tax_rates', 'rate', 'numeric(6,3)', true, NULL),
  ('tax_rates', 'sgst', 'numeric(6,3)', false, NULL),
  ('tax_rates', 'tenant_id', 'uuid', false, NULL),
  ('tds_rates', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('tds_rates', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('tds_rates', 'rate', 'numeric(6,3)', true, NULL),
  ('tds_rates', 'tenant_id', 'uuid', false, NULL),
  ('tds_rates', 'threshold', 'numeric(14,2)', false, '0'),
  ('tenants', 'plan', 'text', true, '''FREE''::text'),
  ('terms_and_conditions', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('terms_and_conditions', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('terms_and_conditions', 'is_default', 'boolean', false, 'false'),
  ('terms_and_conditions', 'title', 'text', true, NULL),
  ('terms_and_conditions', 'updated_at', 'timestamp with time zone', false, 'now()'),
  ('warehouse_stock', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('warehouse_stock', 'quantity', 'numeric(14,3)', false, '0'),
  ('warehouse_stock', 'updated_at', 'timestamp with time zone', false, 'now()'),
  ('warehouses', 'created_at', 'timestamp with time zone', false, 'now()'),
  ('warehouses', 'id', 'text', true, '(gen_random_uuid())::text'),
  ('warehouses', 'is_default', 'boolean', false, 'false'),
  ('warehouses', 'updated_at', 'timestamp with time zone', false, 'now()');

-- Current definition of a spec column on this database (NULL row if missing).
CREATE TEMP VIEW _lvl_cur AS
SELECT s.tbl, s.col, s.typ, s.want_nn, s.dflt,
       c.oid AS relid, a.attnum,
       format_type(a.atttypid, a.atttypmod) AS cur_typ,
       a.attnotnull AS cur_nn,
       pg_get_expr(d.adbin, d.adrelid) AS cur_df,
       a.attgenerated::text AS cur_gen
  FROM _lvl_spec s
  LEFT JOIN pg_class c
         ON c.relnamespace = 'public'::regnamespace
        AND c.relname = s.tbl
        AND c.relkind IN ('r', 'p')
  LEFT JOIN pg_attribute a
         ON a.attrelid = c.oid
        AND a.attname = s.col
        AND a.attnum > 0
        AND NOT a.attisdropped
  LEFT JOIN pg_attrdef d
         ON d.adrelid = a.attrelid
        AND d.adnum = a.attnum;

-- ----------------------------------------------------------------------------
-- 3. Lock every table touched, before counting, so no row can arrive between
--    the checks and the change.
-- ----------------------------------------------------------------------------
DO $lock$
DECLARE
  t text;
BEGIN
  FOR t IN SELECT DISTINCT tbl FROM _lvl_spec ORDER BY tbl LOOP
    IF to_regclass(format('public.%I', t)) IS NOT NULL THEN
      EXECUTE format('LOCK TABLE public.%I IN ACCESS EXCLUSIVE MODE', t);
    END IF;
  END LOOP;
END
$lock$;

-- ----------------------------------------------------------------------------
-- 4. Checks. Collects every problem, then raises once. Changes nothing.
-- ----------------------------------------------------------------------------
DO $pre$
DECLARE
  r      record;
  n      bigint;
  prob   text[] := '{}';
  p      int;
  sc     int;
  f_dblank boolean := (SELECT enabled FROM _lvl_fix WHERE name = 'date_blank_to_null');
  f_dts    boolean := (SELECT enabled FROM _lvl_fix WHERE name = 'date_timestamp_text_to_ist_date');
  f_jblank boolean := (SELECT enabled FROM _lvl_fix WHERE name = 'json_blank_to_null');
  f_jtext  boolean := (SELECT enabled FROM _lvl_fix WHERE name = 'json_plain_text_to_json_string');
  f_round  boolean := (SELECT enabled FROM _lvl_fix WHERE name = 'numeric_round_to_new_scale');
  f_src    boolean := (SELECT enabled FROM _lvl_fix WHERE name = 'sales_source_app_null_to_web');
BEGIN
  FOR r IN SELECT * FROM _lvl_cur ORDER BY tbl, col LOOP
    IF r.attnum IS NULL THEN
      prob := prob || format('%s.%s: column not found on this database', r.tbl, r.col);
      CONTINUE;
    END IF;
    IF r.cur_gen <> '' THEN
      prob := prob || format('%s.%s: is a generated column; not handled', r.tbl, r.col);
      CONTINUE;
    END IF;

    IF r.cur_typ <> r.typ THEN
      IF r.cur_typ = 'text' AND r.typ = 'date' THEN
        EXECUTE format($q$SELECT count(*) FROM public.%I WHERE btrim(%I) = ''$q$, r.tbl, r.col) INTO n;
        IF n > 0 AND NOT f_dblank THEN
          prob := prob || format('%s.%s: %s blank text value(s) cannot become a date (optional fix: date_blank_to_null)', r.tbl, r.col, n);
        ELSIF n > 0 AND r.want_nn THEN
          prob := prob || format('%s.%s: %s blank text value(s) would become NULL but the column is NOT NULL on production', r.tbl, r.col, n);
        END IF;

        EXECUTE format($q$SELECT count(*) FROM public.%I
                           WHERE btrim(%I) ~ '^\d{4}-\d{2}-\d{2}$'
                             AND NOT pg_input_is_valid(btrim(%I), 'date')$q$, r.tbl, r.col, r.col) INTO n;
        IF n > 0 THEN
          prob := prob || format('%s.%s: %s YYYY-MM-DD value(s) are not real dates (no fix offered)', r.tbl, r.col, n);
        END IF;

        EXECUTE format($q$SELECT count(*) FROM public.%I
                           WHERE btrim(%I) ~ '^\d{4}-\d{2}-\d{2}[T ]'
                             AND pg_input_is_valid(btrim(%I), 'timestamptz')$q$, r.tbl, r.col, r.col) INTO n;
        IF n > 0 AND NOT f_dts THEN
          prob := prob || format('%s.%s: %s timestamp text value(s) would lose their time of day (optional fix: date_timestamp_text_to_ist_date)', r.tbl, r.col, n);
        END IF;

        EXECUTE format($q$SELECT count(*) FROM public.%I
                           WHERE btrim(%I) <> ''
                             AND btrim(%I) !~ '^\d{4}-\d{2}-\d{2}$'
                             AND NOT (btrim(%I) ~ '^\d{4}-\d{2}-\d{2}[T ]'
                                      AND pg_input_is_valid(btrim(%I), 'timestamptz'))$q$,
                       r.tbl, r.col, r.col, r.col, r.col) INTO n;
        IF n > 0 THEN
          prob := prob || format('%s.%s: %s value(s) are neither YYYY-MM-DD nor an ISO timestamp (no fix offered)', r.tbl, r.col, n);
        END IF;

      ELSIF r.cur_typ = 'text' AND r.typ = 'jsonb' THEN
        EXECUTE format($q$SELECT count(*) FROM public.%I WHERE btrim(%I) = ''$q$, r.tbl, r.col) INTO n;
        IF n > 0 AND NOT f_jblank THEN
          prob := prob || format('%s.%s: %s blank text value(s) are not JSON (optional fix: json_blank_to_null)', r.tbl, r.col, n);
        END IF;
        EXECUTE format($q$SELECT count(*) FROM public.%I
                           WHERE btrim(%I) <> '' AND NOT pg_input_is_valid(%I, 'jsonb')$q$, r.tbl, r.col, r.col) INTO n;
        IF n > 0 AND NOT f_jtext THEN
          prob := prob || format('%s.%s: %s text value(s) are not JSON (optional fix: json_plain_text_to_json_string)', r.tbl, r.col, n);
        END IF;

      ELSIF r.cur_typ = 'uuid' AND r.typ = 'text' THEN
        NULL;  -- every uuid has a text form

      ELSIF r.cur_typ ~ '^numeric(\(\d+,\d+\))?$' AND r.typ ~ '^numeric(\(\d+,\d+\))?$' THEN
        IF r.typ ~ '^numeric\(\d+,\d+\)$' THEN
          p  := substring(r.typ FROM '^numeric\((\d+),')::int;
          sc := substring(r.typ FROM ',(\d+)\)$')::int;
          EXECUTE format('SELECT count(*) FROM public.%I WHERE abs(round(%I, %s)) >= 10::numeric ^ %s',
                         r.tbl, r.col, sc, p - sc) INTO n;
          IF n > 0 THEN
            prob := prob || format('%s.%s: %s value(s) overflow %s (no fix offered)', r.tbl, r.col, n, r.typ);
          END IF;
          EXECUTE format('SELECT count(*) FROM public.%I WHERE %I <> round(%I, %s)',
                         r.tbl, r.col, r.col, sc) INTO n;
          IF n > 0 AND NOT f_round THEN
            prob := prob || format('%s.%s: %s value(s) have more than %s decimals and would be rounded (optional fix: numeric_round_to_new_scale)', r.tbl, r.col, n, sc);
          END IF;
        END IF;  -- to plain numeric: every value fits

      ELSE
        prob := prob || format('%s.%s: change %s -> %s is not handled by this file', r.tbl, r.col, r.cur_typ, r.typ);
      END IF;
    END IF;

    IF r.want_nn AND NOT r.cur_nn THEN
      EXECUTE format('SELECT count(*) FROM public.%I WHERE %I IS NULL', r.tbl, r.col) INTO n;
      IF n > 0 AND NOT (r.tbl = 'sales' AND r.col = 'source_app' AND f_src) THEN
        prob := prob || format('%s.%s: %s NULL value(s); production has NOT NULL%s', r.tbl, r.col, n,
                               CASE WHEN r.tbl = 'sales' AND r.col = 'source_app'
                                    THEN ' (optional fix: sales_source_app_null_to_web)'
                                    ELSE ' (no fix offered)' END);
      END IF;
    END IF;
  END LOOP;

  -- Dependents this file does not recreate, on any column it retypes.
  FOR r IN
    SELECT k.tbl, k.col,
           CASE d.classid
             WHEN 'pg_rewrite'::regclass THEN 'view ' || (SELECT ev_class::regclass::text FROM pg_rewrite WHERE oid = d.objid)
             WHEN 'pg_policy'::regclass  THEN 'policy ' || (SELECT polname FROM pg_policy WHERE oid = d.objid)
             WHEN 'pg_attrdef'::regclass THEN 'generated column default ' || d.objid::text
           END AS what
      FROM _lvl_cur k
      JOIN pg_depend d
        ON d.refclassid = 'pg_class'::regclass
       AND d.refobjid = k.relid
       AND d.refobjsubid = k.attnum
     WHERE k.cur_typ <> k.typ
       AND (d.classid IN ('pg_rewrite'::regclass, 'pg_policy'::regclass)
            OR (d.classid = 'pg_attrdef'::regclass
                AND NOT EXISTS (SELECT 1 FROM pg_attrdef ad
                                 WHERE ad.oid = d.objid AND ad.adnum = k.attnum)))
  LOOP
    prob := prob || format('%s.%s: used by %s, which this file does not recreate', r.tbl, r.col, r.what);
  END LOOP;

  IF cardinality(prob) > 0 THEN
    RAISE EXCEPTION 'dev_level_column_types: % problem(s); nothing changed:%', cardinality(prob),
      E'\n  ' || array_to_string(prob, E'\n  ');
  END IF;
END
$pre$;

-- ----------------------------------------------------------------------------
-- 5. Save, then drop, user triggers that name a column being retyped.
-- ----------------------------------------------------------------------------
CREATE TEMP TABLE _lvl_trg (
  tbl     text NOT NULL,
  tgname  text NOT NULL,
  def     text NOT NULL,
  enabled text NOT NULL,
  cmt     text,
  PRIMARY KEY (tbl, tgname)
) ON COMMIT DROP;

INSERT INTO _lvl_trg (tbl, tgname, def, enabled, cmt)
SELECT DISTINCT k.tbl, t.tgname, pg_get_triggerdef(t.oid), t.tgenabled::text,
       obj_description(t.oid, 'pg_trigger')
  FROM _lvl_cur k
  JOIN pg_depend d
    ON d.classid = 'pg_trigger'::regclass
   AND d.refclassid = 'pg_class'::regclass
   AND d.refobjid = k.relid
   AND d.refobjsubid = k.attnum
  JOIN pg_trigger t ON t.oid = d.objid AND NOT t.tgisinternal
 WHERE k.cur_typ <> k.typ
    OR (k.tbl = 'sales' AND k.col = 'source_app' AND k.want_nn AND NOT k.cur_nn
        AND (SELECT enabled FROM _lvl_fix WHERE name = 'sales_source_app_null_to_web'));

DO $droptrg$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM _lvl_trg ORDER BY tbl, tgname LOOP
    EXECUTE format('DROP TRIGGER %I ON public.%I', r.tgname, r.tbl);
    RAISE NOTICE 'dev_level_column_types: dropped trigger %.% (recreated below)', r.tbl, r.tgname;
  END LOOP;
END
$droptrg$;

-- ----------------------------------------------------------------------------
-- 6. Change the columns: one ALTER TABLE per table (one rewrite per table).
-- ----------------------------------------------------------------------------
DO $alter$
DECLARE
  t      text;
  r      record;
  cmds   text[];
  expr   text;
  n      bigint;
  f_src  boolean := (SELECT enabled FROM _lvl_fix WHERE name = 'sales_source_app_null_to_web');
  total  int := 0;
BEGIN
  FOR t IN SELECT DISTINCT tbl FROM _lvl_spec ORDER BY tbl LOOP
    cmds := '{}';
    FOR r IN SELECT * FROM _lvl_cur WHERE tbl = t ORDER BY col LOOP
      CONTINUE WHEN r.cur_typ = r.typ AND r.cur_nn = r.want_nn
                AND r.cur_df IS NOT DISTINCT FROM r.dflt;
      total := total + 1;

      expr := NULL;
      IF r.cur_typ <> r.typ THEN
        IF r.typ = 'date' THEN
          -- Section 4 has refused any row the approved fixes do not cover.
          expr := format($e$CASE WHEN btrim(%1$I) = '' THEN NULL
                                 WHEN btrim(%1$I) ~ '^\d{4}-\d{2}-\d{2}$' THEN btrim(%1$I)::date
                                 ELSE (btrim(%1$I)::timestamptz AT TIME ZONE 'Asia/Kolkata')::date END$e$, r.col);
        ELSIF r.typ = 'jsonb' THEN
          expr := format($e$CASE WHEN btrim(%1$I) = '' THEN NULL
                                 WHEN pg_input_is_valid(%1$I, 'jsonb') THEN %1$I::jsonb
                                 ELSE to_jsonb(%1$I) END$e$, r.col);
        ELSE
          expr := format('%I::%s', r.col, r.typ);
        END IF;
      ELSIF t = 'sales' AND r.col = 'source_app' AND r.want_nn AND NOT r.cur_nn AND f_src THEN
        EXECUTE 'SELECT count(*) FROM public.sales WHERE source_app IS NULL' INTO n;
        IF n > 0 THEN
          expr := format('coalesce(%I, %L)', r.col, 'WEB');
        END IF;
      END IF;

      IF r.cur_df IS NOT NULL AND (expr IS NOT NULL OR r.cur_df IS DISTINCT FROM r.dflt) THEN
        cmds := cmds || format('ALTER COLUMN %I DROP DEFAULT', r.col);
      END IF;
      IF expr IS NOT NULL THEN
        cmds := cmds || format('ALTER COLUMN %I TYPE %s USING %s', r.col, r.typ, expr);
      END IF;
      IF r.want_nn AND NOT r.cur_nn THEN
        cmds := cmds || format('ALTER COLUMN %I SET NOT NULL', r.col);
      ELSIF NOT r.want_nn AND r.cur_nn THEN
        cmds := cmds || format('ALTER COLUMN %I DROP NOT NULL', r.col);
      END IF;
      IF r.dflt IS NOT NULL AND (expr IS NOT NULL OR r.cur_df IS DISTINCT FROM r.dflt) THEN
        cmds := cmds || format('ALTER COLUMN %I SET DEFAULT %s', r.col, r.dflt);
      END IF;
    END LOOP;

    IF cardinality(cmds) > 0 THEN
      EXECUTE format('ALTER TABLE public.%I ', t) || array_to_string(cmds, ', ');
      RAISE NOTICE 'dev_level_column_types: public.% (% change(s))', t, cardinality(cmds);
    END IF;
  END LOOP;
  RAISE NOTICE 'dev_level_column_types: % column(s) changed', total;
END
$alter$;

-- ----------------------------------------------------------------------------
-- 7. Recreate the saved triggers exactly as they were.
-- ----------------------------------------------------------------------------
DO $mktrg$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM _lvl_trg ORDER BY tbl, tgname LOOP
    EXECUTE r.def;
    IF r.enabled = 'D' THEN
      EXECUTE format('ALTER TABLE public.%I DISABLE TRIGGER %I', r.tbl, r.tgname);
    ELSIF r.enabled = 'R' THEN
      EXECUTE format('ALTER TABLE public.%I ENABLE REPLICA TRIGGER %I', r.tbl, r.tgname);
    ELSIF r.enabled = 'A' THEN
      EXECUTE format('ALTER TABLE public.%I ENABLE ALWAYS TRIGGER %I', r.tbl, r.tgname);
    END IF;
    IF r.cmt IS NOT NULL THEN
      EXECUTE format('COMMENT ON TRIGGER %I ON public.%I IS %L', r.tgname, r.tbl, r.cmt);
    END IF;
  END LOOP;
END
$mktrg$;

-- ----------------------------------------------------------------------------
-- 8. Self-check: every pinned column now equals production, and every saved
--    trigger is back, identical. Raises (rolling everything back) otherwise.
-- ----------------------------------------------------------------------------
DO $verify$
DECLARE
  r    record;
  bad  text[] := '{}';
BEGIN
  FOR r IN SELECT * FROM _lvl_cur ORDER BY tbl, col LOOP
    IF r.attnum IS NULL
       OR r.cur_typ <> r.typ
       OR r.cur_nn <> r.want_nn
       OR r.cur_df IS DISTINCT FROM r.dflt THEN
      bad := bad || format('%s.%s: have %s / %s / %s, want %s / %s / %s',
                           r.tbl, r.col,
                           r.cur_typ, CASE WHEN r.cur_nn THEN 'NOT NULL' ELSE 'NULL' END, coalesce(r.cur_df, '(no default)'),
                           r.typ, CASE WHEN r.want_nn THEN 'NOT NULL' ELSE 'NULL' END, coalesce(r.dflt, '(no default)'));
    END IF;
  END LOOP;

  FOR r IN
    SELECT s.tbl, s.tgname
      FROM _lvl_trg s
     WHERE NOT EXISTS (
             SELECT 1 FROM pg_trigger t
              WHERE t.tgrelid = format('public.%I', s.tbl)::regclass
                AND t.tgname = s.tgname
                AND pg_get_triggerdef(t.oid) = s.def
                AND t.tgenabled::text = s.enabled
                AND obj_description(t.oid, 'pg_trigger') IS NOT DISTINCT FROM s.cmt)
  LOOP
    bad := bad || format('trigger %s.%s did not come back identical', r.tbl, r.tgname);
  END LOOP;

  IF cardinality(bad) > 0 THEN
    RAISE EXCEPTION 'dev_level_column_types: self-check failed, rolling back:%',
      E'\n  ' || array_to_string(bad, E'\n  ');
  END IF;
  RAISE NOTICE 'dev_level_column_types: self-check passed (% columns match production)',
    (SELECT count(*) FROM _lvl_spec);
END
$verify$;

DROP VIEW _lvl_cur;

COMMIT;
