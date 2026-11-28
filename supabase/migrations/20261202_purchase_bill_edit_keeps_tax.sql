-- Editing a purchase bill keeps, and re-saves, each line's tax.
--
-- 20261201 made purchase lines store their GST. An edit must not lose it.
-- Two rules, per line:
--   * the edit sends tax  -> it is checked and saved, exactly as on entry;
--   * the edit sends none -> the saved tax is left as it is. An old app (or
--     a phone that knows nothing of tax) cannot blank it.
--
-- 1. purchase_line_tax_verdict(): the checks and the ITC decision, now in one
--    place for the edit path (process_purchase carries the same rules inline
--    from 20261201; both raise the same PURCHASE_TAX_* errors).
-- 2. edit_purchase gains the same eight optional tax parameters as
--    process_purchase. Body as live on dev and production (md5
--    d4c33f751213a1fa0eb24adbb452783d) with the tax in the SAME UPDATE, so
--    the ledger trigger on purchases fires once, as before. The 12-argument
--    signature is dropped here, or every call that omits the new parameters
--    would be "not unique". Grants as production: authenticated, service_role.
-- 3. edit_purchase_bill (signature unchanged: lines are jsonb) passes each
--    line's tax keys through when present. Body as read from production's
--    catalog on 2026-11-28 (md5 7ea4c7161a55d2b1ac2d57f5db887df4), recorded
--    here in full for the first time.
--    bill_id is added IF NOT EXISTS: a no-op on production, where
--    20260809_purchases_bill_id created it; dev trails and lacked it.
--
-- Stock cost is untouched: recost_purchase_batches / resync_purchase_batch
-- are called exactly as before. No trigger is added (app.restoring has
-- nothing to cover); backup/restore copies every column already.

ALTER TABLE public.purchases ADD COLUMN IF NOT EXISTS bill_id text;

-- ── 1. the verdict ────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.purchase_line_tax_verdict(
  p_tenant_id uuid, p_supplier_id text, p_total_amount numeric,
  p_taxable_amount numeric, p_tax_rate numeric,
  p_cgst_amount numeric, p_sgst_amount numeric, p_igst_amount numeric,
  p_itc_eligible boolean, p_supplier_gstin text,
  OUT has_tax boolean, OUT supplier_gstin text, OUT itc_eligible boolean)
 LANGUAGE plpgsql
 STABLE
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_tax  numeric;
  v_reg  text;
  v_mode text;
  v_shop text;
  v_g    text;
BEGIN
  has_tax := p_tax_rate IS NOT NULL OR p_taxable_amount IS NOT NULL
          OR p_cgst_amount IS NOT NULL OR p_sgst_amount IS NOT NULL OR p_igst_amount IS NOT NULL;
  IF NOT has_tax THEN
    RETURN;
  END IF;

  IF p_tax_rate IS NULL OR p_taxable_amount IS NULL THEN
    RAISE EXCEPTION 'PURCHASE_TAX_INCOMPLETE: a line with tax needs both its rate and its taxable value';
  END IF;
  IF p_tax_rate < 0 OR p_tax_rate > 100 OR p_taxable_amount < 0
     OR COALESCE(p_cgst_amount, 0) < 0 OR COALESCE(p_sgst_amount, 0) < 0 OR COALESCE(p_igst_amount, 0) < 0 THEN
    RAISE EXCEPTION 'PURCHASE_TAX_INVALID: rate must be 0-100 and no figure may be negative';
  END IF;
  IF COALESCE(p_igst_amount, 0) > 0 AND (COALESCE(p_cgst_amount, 0) + COALESCE(p_sgst_amount, 0)) > 0 THEN
    RAISE EXCEPTION 'PURCHASE_TAX_INVALID: a line is either IGST or CGST+SGST, not both';
  END IF;
  v_tax := COALESCE(p_cgst_amount, 0) + COALESCE(p_sgst_amount, 0) + COALESCE(p_igst_amount, 0);
  IF abs(v_tax - round(p_taxable_amount * p_tax_rate / 100, 2)) > 0.05 THEN
    RAISE EXCEPTION 'PURCHASE_TAX_MISMATCH: tax % is not % %% of %', v_tax, p_tax_rate, p_taxable_amount;
  END IF;
  IF p_taxable_amount > COALESCE(p_total_amount, 0) + 0.05 THEN
    RAISE EXCEPTION 'PURCHASE_TAX_INVALID: taxable value % is more than the line amount %', p_taxable_amount, p_total_amount;
  END IF;

  SELECT s.gstin INTO v_g FROM public.suppliers s
   WHERE s.id = p_supplier_id AND s.tenant_id = p_tenant_id LIMIT 1;
  supplier_gstin := upper(regexp_replace(COALESCE(NULLIF(trim(p_supplier_gstin), ''), v_g, ''), '\s', '', 'g'));
  IF supplier_gstin !~ '^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z][0-9A-Z]Z[0-9A-Z]$' THEN
    supplier_gstin := NULL;
  END IF;

  -- Same rule as gstDocument.resolveRegistrationType; to_jsonb because
  -- gst_registration_type is not on production yet.
  SELECT upper(COALESCE(to_jsonb(bp) ->> 'gst_registration_type', '')),
         upper(COALESCE(bp.tax_mode, '')), trim(COALESCE(bp.gst_no, ''))
    INTO v_reg, v_mode, v_shop
    FROM public.business_profile bp WHERE bp.tenant_id = p_tenant_id
   ORDER BY bp.updated_at DESC NULLS LAST LIMIT 1;
  IF COALESCE(v_reg, '') NOT IN ('REGULAR', 'COMPOSITION', 'UNREGISTERED') THEN
    v_reg := CASE WHEN COALESCE(v_mode, '') = 'NONE' OR COALESCE(v_shop, '') = '' THEN 'UNREGISTERED' ELSE 'REGULAR' END;
  END IF;
  itc_eligible := COALESCE(p_itc_eligible, TRUE) AND v_reg = 'REGULAR' AND supplier_gstin IS NOT NULL;
END
$function$;

-- Internal: called from the SECURITY DEFINER write functions only.
REVOKE ALL ON FUNCTION public.purchase_line_tax_verdict(uuid, text, numeric, numeric, numeric, numeric, numeric, numeric, boolean, text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.purchase_line_tax_verdict(uuid, text, numeric, numeric, numeric, numeric, numeric, numeric, boolean, text)
  TO service_role;

-- ── 2. edit_purchase ──────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.edit_purchase(
  p_purchase_id text, p_tenant_id uuid, p_product_id text, p_supplier_id text,
  p_quantity numeric, p_total_amount numeric, p_unit_cost numeric, p_payment_type text,
  p_date text, p_notes text, p_user_id text, p_account_id text DEFAULT NULL::text,
  p_taxable_amount numeric DEFAULT NULL::numeric, p_tax_rate numeric DEFAULT NULL::numeric,
  p_cgst_amount numeric DEFAULT NULL::numeric, p_sgst_amount numeric DEFAULT NULL::numeric,
  p_igst_amount numeric DEFAULT NULL::numeric, p_itc_eligible boolean DEFAULT NULL::boolean,
  p_supplier_gstin text DEFAULT NULL::text, p_place_of_supply text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_old_total    numeric;
  v_old_type     text;
  v_old_supplier text;
  v_old_qty      numeric;
  v_old_product  text;
  v_old_date     date;
  v_supplier_nm  text;
  v_qty_delta    numeric;
  v_loc          uuid;
  v_t            record;
BEGIN
  IF NOT (is_global_admin() OR p_tenant_id = current_tenant_id()) THEN
    RAISE EXCEPTION 'Not authorised for tenant %', p_tenant_id;
  END IF;

  SELECT total_amount, payment_type, supplier_id, quantity, linked_product_id, date::date
    INTO v_old_total, v_old_type, v_old_supplier, v_old_qty, v_old_product, v_old_date
  FROM public.purchases
  WHERE id = p_purchase_id AND tenant_id = p_tenant_id AND deleted_at IS NULL
  FOR UPDATE;

  IF v_old_total IS NULL THEN
    RAISE EXCEPTION 'Purchase % not found for tenant %', p_purchase_id, p_tenant_id;
  END IF;

  v_qty_delta := COALESCE(p_quantity,0) - COALESCE(v_old_qty,0);

  SELECT name INTO v_supplier_nm
  FROM public.suppliers WHERE id = p_supplier_id AND tenant_id = p_tenant_id;

  -- Tax sent: checked and saved. None sent: the saved tax stays as it is.
  SELECT * INTO v_t FROM public.purchase_line_tax_verdict(
    p_tenant_id, p_supplier_id, p_total_amount, p_taxable_amount, p_tax_rate,
    p_cgst_amount, p_sgst_amount, p_igst_amount, p_itc_eligible, p_supplier_gstin);

  UPDATE public.purchases
     SET linked_product_id = p_product_id,
         supplier_id       = p_supplier_id,
         supplier_name     = COALESCE(v_supplier_nm, supplier_name),
         quantity          = p_quantity,
         total_amount      = p_total_amount,
         payment_type      = p_payment_type,
         date              = p_date,
         notes             = p_notes,
         taxable_amount    = CASE WHEN v_t.has_tax THEN round(p_taxable_amount, 2) ELSE taxable_amount END,
         tax_rate          = CASE WHEN v_t.has_tax THEN p_tax_rate ELSE tax_rate END,
         cgst_amount       = CASE WHEN v_t.has_tax THEN round(COALESCE(p_cgst_amount, 0), 2) ELSE cgst_amount END,
         sgst_amount       = CASE WHEN v_t.has_tax THEN round(COALESCE(p_sgst_amount, 0), 2) ELSE sgst_amount END,
         igst_amount       = CASE WHEN v_t.has_tax THEN round(COALESCE(p_igst_amount, 0), 2) ELSE igst_amount END,
         itc_eligible      = CASE WHEN v_t.has_tax THEN v_t.itc_eligible ELSE itc_eligible END,
         supplier_gstin    = CASE WHEN v_t.has_tax THEN v_t.supplier_gstin ELSE supplier_gstin END,
         place_of_supply   = CASE WHEN v_t.has_tax THEN COALESCE(NULLIF(trim(p_place_of_supply), ''), place_of_supply) ELSE place_of_supply END
   WHERE id = p_purchase_id AND tenant_id = p_tenant_id;

  IF COALESCE(p_unit_cost,0) > 0 THEN
    PERFORM public.recost_purchase_batches(p_purchase_id, p_unit_cost, p_tenant_id);
  END IF;

  IF p_product_id IS DISTINCT FROM v_old_product
     OR v_qty_delta <> 0
     OR p_date::date IS DISTINCT FROM v_old_date
     OR p_supplier_id IS DISTINCT FROM v_old_supplier THEN
    PERFORM public.resync_purchase_batch(p_purchase_id, p_tenant_id);
  END IF;

  IF v_qty_delta <> 0 AND p_product_id IS NOT NULL THEN
    SELECT id INTO v_loc FROM public.inventory_locations
    WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE' LIMIT 1;

    IF v_loc IS NOT NULL THEN
      PERFORM public.adjust_inventory_atomic(
        p_product_id, v_loc, v_qty_delta,
        'Purchase edit: ' || p_purchase_id, p_user_id, p_tenant_id);
    END IF;
  END IF;

  PERFORM public.reconcile_purchase_money(
    p_purchase_id, p_tenant_id, v_old_total, v_old_type, v_old_supplier, p_account_id);
END;
$function$;

DROP FUNCTION IF EXISTS public.edit_purchase(
  text, uuid, text, text, numeric, numeric, numeric, text, text, text, text, text);

REVOKE ALL ON FUNCTION public.edit_purchase(
  text, uuid, text, text, numeric, numeric, numeric, text, text, text, text, text,
  numeric, numeric, numeric, numeric, numeric, boolean, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.edit_purchase(
  text, uuid, text, text, numeric, numeric, numeric, text, text, text, text, text,
  numeric, numeric, numeric, numeric, numeric, boolean, text, text) TO authenticated, service_role;

-- ── 3. edit_purchase_bill ─────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.edit_purchase_bill(p_tenant_id uuid, p_bill_id text, p_supplier_id text, p_payment_type text, p_date text, p_bill_no text, p_lines jsonb, p_user_id text DEFAULT NULL::text, p_account_id text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_line   jsonb;
  v_ids    text[];
  v_known  text[];
  v_count  integer := 0;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF p_bill_id IS NULL OR p_lines IS NULL OR jsonb_array_length(p_lines) = 0 THEN
    RAISE EXCEPTION 'edit_purchase_bill needs a bill and at least one line';
  END IF;

  -- Lock the bill's rows so a concurrent settle or edit cannot interleave.
  PERFORM 1 FROM public.purchases
   WHERE tenant_id = p_tenant_id AND bill_id = p_bill_id AND deleted_at IS NULL
   FOR UPDATE;

  SELECT ARRAY_AGG(id ORDER BY created_at) INTO v_known
  FROM public.purchases
  WHERE tenant_id = p_tenant_id AND bill_id = p_bill_id AND deleted_at IS NULL;

  IF v_known IS NULL THEN
    RAISE EXCEPTION 'Bill % not found, or already deleted', p_bill_id;
  END IF;

  SELECT ARRAY_AGG(value->>'id') INTO v_ids FROM jsonb_array_elements(p_lines);

  -- Every submitted line must belong to this bill, and every line of the bill
  -- must be submitted. A partial payload would leave un-named lines on the old
  -- header -- the exact split this function exists to prevent.
  IF EXISTS (SELECT 1 FROM unnest(v_ids) x WHERE x <> ALL(v_known)) THEN
    RAISE EXCEPTION 'A submitted line does not belong to bill %', p_bill_id;
  END IF;
  IF EXISTS (SELECT 1 FROM unnest(v_known) x WHERE x <> ALL(v_ids)) THEN
    RAISE EXCEPTION 'Bill % has % lines but only % were submitted -- edit the whole bill or none of it',
      p_bill_id, array_length(v_known,1), array_length(v_ids,1);
  END IF;

  FOR v_line IN SELECT * FROM jsonb_array_elements(p_lines) LOOP
    PERFORM public.edit_purchase(
      p_purchase_id := v_line->>'id',
      p_tenant_id   := p_tenant_id,
      p_product_id  := v_line->>'product_id',
      p_supplier_id := p_supplier_id,
      p_quantity    := (v_line->>'quantity')::numeric,
      p_total_amount:= (v_line->>'total_amount')::numeric,
      p_unit_cost   := NULLIF(v_line->>'unit_cost','')::numeric,
      p_payment_type:= p_payment_type,
      p_date        := p_date,
      p_notes       := v_line->>'notes',
      p_user_id     := p_user_id,
      p_account_id  := p_account_id,
      -- The line's tax, when the client sent it. A client that sends none
      -- (an older app) leaves the saved tax untouched.
      p_taxable_amount := NULLIF(v_line->>'taxable_amount','')::numeric,
      p_tax_rate       := NULLIF(v_line->>'tax_rate','')::numeric,
      p_cgst_amount    := NULLIF(v_line->>'cgst_amount','')::numeric,
      p_sgst_amount    := NULLIF(v_line->>'sgst_amount','')::numeric,
      p_igst_amount    := NULLIF(v_line->>'igst_amount','')::numeric,
      p_itc_eligible   := NULLIF(v_line->>'itc_eligible','')::boolean,
      p_supplier_gstin := NULLIF(v_line->>'supplier_gstin',''),
      p_place_of_supply:= NULLIF(v_line->>'place_of_supply','')
    );
    v_count := v_count + 1;
  END LOOP;

  -- bill_no is bill-level and edit_purchase does not carry it. Keep the lines on
  -- one bill explicitly: the header moved for all of them together, so the
  -- grouping must not be re-derived from the new values.
  UPDATE public.purchases
     SET bill_no = NULLIF(p_bill_no, ''), bill_id = p_bill_id, updated_at = now()
   WHERE tenant_id = p_tenant_id AND bill_id = p_bill_id AND deleted_at IS NULL;

  RETURN jsonb_build_object('bill_id', p_bill_id, 'lines_updated', v_count);
END $function$;

REVOKE ALL ON FUNCTION public.edit_purchase_bill(uuid, text, text, text, text, text, jsonb, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.edit_purchase_bill(uuid, text, text, text, text, text, jsonb, text, text) TO authenticated, service_role;

DO $chk$
DECLARE v_n int;
BEGIN
  SELECT count(*) INTO v_n FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname IN ('edit_purchase', 'edit_purchase_bill', 'process_purchase');
  IF v_n <> 3 THEN
    RAISE EXCEPTION 'expected one each of edit_purchase, edit_purchase_bill, process_purchase; found % - overloads break callers', v_n;
  END IF;
END $chk$;

NOTIFY pgrst, 'reload schema';
