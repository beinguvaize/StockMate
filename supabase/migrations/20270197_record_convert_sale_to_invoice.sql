-- ============================================================================
-- Record convert_sale_to_invoice as production runs it
-- ============================================================================
--
-- History, not a change. convert_sale_to_invoice (the GST tax invoice made
-- from a counter bill) runs on production but no migration in this repo
-- creates it: 20260527_invoice_tax_split describes it and
-- 20270141_close_access_holes_2_shop_check patches it by anchor, but the
-- base body was only ever applied straight to the database. This file
-- re-creates it exactly as production has it, read from production's catalog
-- (pg_get_functiondef) on 14 Dec 2026, in the style of
-- 20261130_record_supplier_payment_functions.
--
-- Production on 14 Dec 2026:
--   signature   convert_sale_to_invoice(text, uuid, text, text, text, text,
--               text, text, integer, text, text) -- the only one (11 args)
--   prosrc md5  2ce9b06d08628a2b8bb068f97f4d61d8
--   returns     jsonb; LANGUAGE plpgsql; VOLATILE (provolatile 'v');
--               SECURITY DEFINER; SET search_path = public; owner postgres
--   proacl      {postgres=X, authenticated=X, service_role=X}
--               (no PUBLIC, no anon)
--
-- Safe on production: it refuses (and changes nothing) unless the live body
-- is byte-for-byte the one recorded here and is the only signature; when it
-- is, CREATE OR REPLACE writes the same body, the same settings and the same
-- grants, so nothing changes in effect. On a database that does not have the
-- function it creates it. Checked after: body md5, volatility, SECURITY
-- DEFINER, search_path, owner, grants, one signature.
-- ============================================================================

DO $guard$
DECLARE
  v_sig text := 'public.convert_sale_to_invoice(text,uuid,text,text,text,text,text,text,integer,text,text)';
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'convert_sale_to_invoice' AND pronamespace = 'public'::regnamespace) > 1 THEN
    RAISE EXCEPTION 'convert_sale_to_invoice has more than one signature: resolve that first';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'convert_sale_to_invoice' AND pronamespace = 'public'::regnamespace) = 1
     AND to_regprocedure(v_sig) IS NULL THEN
    RAISE EXCEPTION 'convert_sale_to_invoice exists with a different signature: not the recorded one';
  END IF;
  IF to_regprocedure(v_sig) IS NOT NULL
     AND (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> '2ce9b06d08628a2b8bb068f97f4d61d8' THEN
    RAISE EXCEPTION 'convert_sale_to_invoice differs from the body recorded on 14 Dec 2026 (md5 %); re-record it, nothing changed',
      (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure);
  END IF;
END $guard$;

CREATE OR REPLACE FUNCTION public.convert_sale_to_invoice(p_sale_id text, p_user_id uuid, p_client_id text DEFAULT NULL::text, p_client_name text DEFAULT NULL::text, p_gstin text DEFAULT NULL::text, p_address text DEFAULT NULL::text, p_place_of_supply text DEFAULT NULL::text, p_series text DEFAULT 'INV'::text, p_due_days integer DEFAULT 0, p_notes text DEFAULT NULL::text, p_phone text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tenant_id      uuid;
  v_sale           record;
  v_existing_inv   record;
  v_invoice_id     text;
  v_invoice_number text;
  v_fy             text;
  v_next_num       bigint;
  v_total          numeric;
  v_taxable        numeric;
  v_tax            numeric;
  v_invoice_date   date;
  v_due_date       date;
BEGIN
  IF p_gstin IS NULL OR LENGTH(TRIM(p_gstin)) = 0 THEN
    RAISE EXCEPTION 'GSTIN required to issue a GST tax invoice';
  END IF;
  -- The shop comes from p_user_id, so it must be the caller (or a global admin).
  IF p_user_id IS DISTINCT FROM auth.uid() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = '42501';
  END IF;
  SELECT tenant_id INTO v_tenant_id FROM public.users WHERE id = p_user_id::text LIMIT 1;
  IF v_tenant_id IS NULL THEN RAISE EXCEPTION 'User has no tenant assignment'; END IF;
  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id AND tenant_id = v_tenant_id LIMIT 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found for tenant %', p_sale_id, v_tenant_id; END IF;
  IF v_sale.invoice_id IS NOT NULL THEN
    SELECT * INTO v_existing_inv FROM public.invoices WHERE id = v_sale.invoice_id;
    IF FOUND THEN
      RETURN jsonb_build_object('id', v_existing_inv.id, 'invoice_number', v_existing_inv.invoice_number, 'already_existed', true);
    END IF;
  END IF;
  v_fy       := public.current_indian_fy();
  v_next_num := public.next_invoice_number(v_tenant_id, p_series, v_fy);
  v_invoice_number := p_series || '/' || v_fy || '/' || LPAD(v_next_num::text, 4, '0');
  v_invoice_id     := 'INV-' || REPLACE(v_invoice_number, '/', '-');
  v_total        := COALESCE(v_sale."totalAmount", 0);
  v_taxable      := COALESCE(v_sale.subtotal, v_total);
  v_tax          := COALESCE(v_sale.tax, 0);
  v_invoice_date := COALESCE(NULLIF(v_sale.date, '')::date, CURRENT_DATE);
  v_due_date     := v_invoice_date + (COALESCE(p_due_days, 0) || ' days')::interval;
  INSERT INTO public.invoices (
    id, tenant_id, invoice_number, invoice_date, due_date, date,
    client_id, client_name, client_gstin, client_address, client_phone, place_of_supply,
    sale_id, items, taxable_amount, tax_total, grand_total, paid_amount,
    payment_status, created_at)
  VALUES (
    v_invoice_id, v_tenant_id, v_invoice_number, v_invoice_date, v_due_date, v_invoice_date::timestamptz,
    p_client_id, COALESCE(p_client_name, (v_sale."customerInfo"->>'name')),
    UPPER(TRIM(p_gstin)), p_address, p_phone, p_place_of_supply,
    v_sale.id, v_sale.items, v_taxable, v_tax, v_total,
    COALESCE(v_sale."paidAmount", CASE WHEN v_sale."paymentStatus" = 'PAID' THEN v_total ELSE 0 END),
    COALESCE(v_sale."paymentStatus", 'UNPAID'), now());

  -- Promote sale: back-link + override walk-in customer details with the
  -- real client captured at conversion time. Preserve any existing rich
  -- customerInfo by merging, but force name + gstin + address from form.
  UPDATE public.sales
     SET invoice_id = v_invoice_id,
         "shopId"   = COALESCE(p_client_id, "shopId"),
         "customerInfo" = COALESCE("customerInfo", '{}'::jsonb)
                          || jsonb_strip_nulls(jsonb_build_object(
                               'name',    COALESCE(p_client_name, (v_sale."customerInfo"->>'name')),
                               'gstin',   UPPER(TRIM(p_gstin)),
                               'address', p_address,
                               'phone',   p_phone,
                               'state',   p_place_of_supply
                             ))
   WHERE id = p_sale_id;

  RETURN jsonb_build_object('id', v_invoice_id, 'invoice_number', v_invoice_number, 'already_existed', false);
END; $function$;

ALTER FUNCTION public.convert_sale_to_invoice(text,uuid,text,text,text,text,text,text,integer,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.convert_sale_to_invoice(text,uuid,text,text,text,text,text,text,integer,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.convert_sale_to_invoice(text,uuid,text,text,text,text,text,text,integer,text,text) TO authenticated, service_role;

DO $check$
DECLARE
  v_sig text := 'public.convert_sale_to_invoice(text,uuid,text,text,text,text,text,text,integer,text,text)';
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'convert_sale_to_invoice' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'convert_sale_to_invoice: not exactly one signature';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) <> '2ce9b06d08628a2b8bb068f97f4d61d8' THEN
    RAISE EXCEPTION 'convert_sale_to_invoice: recorded body does not reproduce production''s (md5 %)',
      (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure);
  END IF;
  IF (SELECT provolatile::text || '|' || prosecdef::text || '|' || COALESCE(proconfig::text, '') || '|'
             || pg_get_userbyid(proowner)::text || '|' || (SELECT lanname::text FROM pg_language WHERE oid = prolang)
        FROM pg_proc WHERE oid = v_sig::regprocedure)
     IS DISTINCT FROM 'v|true|{search_path=public}|postgres|plpgsql' THEN
    RAISE EXCEPTION 'convert_sale_to_invoice: volatility, SECURITY DEFINER, search_path, owner or language differ';
  END IF;
  IF (SELECT array_agg(x::text ORDER BY x::text) FROM pg_proc p, unnest(p.proacl) x WHERE p.oid = v_sig::regprocedure)
     IS DISTINCT FROM ARRAY['authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres'] THEN
    RAISE EXCEPTION 'convert_sale_to_invoice: grants differ from production''s';
  END IF;
END $check$;

NOTIFY pgrst, 'reload schema';
