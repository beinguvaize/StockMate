-- Purchase lines save their tax, so input tax credit is a figure from the
-- books and not a guess.
--
-- Until now a purchase line stored the money (total_amount) and nothing about
-- the GST inside it, so GSTR-3B section 4, the GSTR-2B reconciliation and the
-- Purchase Register could only say "rate not recorded" for every bill
-- (fix-gst removed the 18% they used to assume).
--
-- 1. Seven NULLABLE columns on purchases (one row = one bill line):
--      taxable_amount, tax_rate, cgst_amount, sgst_amount, igst_amount,
--      itc_eligible, supplier_gstin
--    place_of_supply already exists and is now filled when tax is saved.
--    No backfill. An old row keeps NULLs and stays "rate not recorded";
--    nothing is worked out for it after the fact.
--
-- 2. process_purchase takes eight new parameters, all DEFAULT NULL. The body
--    is production's definition as read from the catalog on 2026-11-28
--    (md5 270ce9751c11ad716e975cc9a5b8871a, 13 arguments), recorded here in
--    full because the repo only ever held patches of it, plus:
--      - the tax columns in the same INSERT (no second UPDATE, so the ledger
--        trigger on purchases fires once, as before);
--      - checks that the tax adds up (CGST+SGST or IGST, never both; the
--        heads equal taxable x rate within 5 paise; no negative figures);
--      - ITC eligibility decided HERE, not by the client: only a REGULAR
--        shop, only with a valid supplier GSTIN.
--    The stock cost is untouched: unit_cost is still total_amount / quantity,
--    and total_amount is still what the caller sent. Cost has always been
--    the bill amount as typed; it stays that.
--    Old app versions omit the new parameters and get exactly the old row.
--    The 12- and 13-argument signatures are dropped in this migration, or
--    every call that omits the new ones would fail as "not unique".
--
-- 3. edit_purchase (same signature) clears a line's saved tax when its
--    amount, product or supplier changes. A saved split that no longer
--    matches the line would be a wrong ITC claim; NULL is an honest "rate not
--    recorded" until the line is saved with tax again.
--
-- No trigger is added, so the app.restoring guard has nothing to cover.
-- Backup / restore: export_shop_table selects * and restore_apply inserts
-- every catalog column of the table, so the new columns travel with no
-- change. A file taken before this migration restores them as NULL.

-- ── 1. columns ────────────────────────────────────────────────────────────

ALTER TABLE public.purchases
  ADD COLUMN IF NOT EXISTS taxable_amount numeric,
  ADD COLUMN IF NOT EXISTS tax_rate       numeric,
  ADD COLUMN IF NOT EXISTS cgst_amount    numeric,
  ADD COLUMN IF NOT EXISTS sgst_amount    numeric,
  ADD COLUMN IF NOT EXISTS igst_amount    numeric,
  ADD COLUMN IF NOT EXISTS itc_eligible   boolean,
  ADD COLUMN IF NOT EXISTS supplier_gstin text,
  ADD COLUMN IF NOT EXISTS place_of_supply text;

DO $c$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conname = 'purchases_tax_figures_sane') THEN
    ALTER TABLE public.purchases ADD CONSTRAINT purchases_tax_figures_sane CHECK (
      (tax_rate IS NULL OR (tax_rate >= 0 AND tax_rate <= 100))
      AND (taxable_amount IS NULL OR taxable_amount >= 0)
      AND (cgst_amount IS NULL OR cgst_amount >= 0)
      AND (sgst_amount IS NULL OR sgst_amount >= 0)
      AND (igst_amount IS NULL OR igst_amount >= 0)
    );
  END IF;
END $c$;

COMMENT ON COLUMN public.purchases.taxable_amount IS 'GST taxable value of this line, as saved. NULL = rate not recorded.';
COMMENT ON COLUMN public.purchases.tax_rate       IS 'GST % on this line, as saved. 0 is a real rate; NULL is not recorded.';
COMMENT ON COLUMN public.purchases.itc_eligible   IS 'Decided by process_purchase: REGULAR shop and a valid supplier GSTIN.';
COMMENT ON COLUMN public.purchases.supplier_gstin IS 'Supplier GSTIN on the bill when its tax was saved.';

-- ── 2. process_purchase ───────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.process_purchase(
  p_id text, p_product_id text, p_quantity numeric, p_total_amount numeric,
  p_supplier_id text, p_payment_type text, p_date text, p_notes text, p_user_id text,
  p_location_id uuid DEFAULT NULL::uuid, p_tenant_id uuid DEFAULT NULL::uuid,
  p_bill_no text DEFAULT NULL::text, p_paid_amount numeric DEFAULT NULL::numeric,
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
  v_tenant_id UUID;
  v_user_tenant UUID;
  v_is_admin BOOLEAN;
  v_target_location UUID;
  v_supplier_name TEXT;
  v_supplier_gstin TEXT;
  v_unit_cost NUMERIC;
  v_received_date DATE;
  v_has_tax BOOLEAN;
  v_tax NUMERIC;
  v_reg TEXT;
  v_mode TEXT;
  v_shop_gstin TEXT;
  v_itc BOOLEAN;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  SELECT tenant_id, (roles @> ARRAY['GLOBAL_ADMIN']::text[])
    INTO v_user_tenant, v_is_admin
  FROM public.users WHERE id = p_user_id LIMIT 1;

  IF p_tenant_id IS NOT NULL AND COALESCE(v_is_admin, FALSE) THEN
    v_tenant_id := p_tenant_id;
  ELSE
    v_tenant_id := v_user_tenant;
  END IF;

  IF v_tenant_id IS NULL THEN
    RAISE EXCEPTION 'Tenant Resolution Failed: User % has no assigned tenant.', p_user_id;
  END IF;

  IF p_location_id IS NOT NULL THEN
    v_target_location := p_location_id;
  ELSE
    SELECT id INTO v_target_location FROM public.inventory_locations
    WHERE tenant_id = v_tenant_id AND type = 'WAREHOUSE' LIMIT 1;
  END IF;

  SELECT name, gstin INTO v_supplier_name, v_supplier_gstin
  FROM public.suppliers
  WHERE id = p_supplier_id AND tenant_id = v_tenant_id
  LIMIT 1;

  -- Tax on the line: all of it or none of it.
  v_has_tax := p_tax_rate IS NOT NULL OR p_taxable_amount IS NOT NULL
            OR p_cgst_amount IS NOT NULL OR p_sgst_amount IS NOT NULL OR p_igst_amount IS NOT NULL;

  IF v_has_tax THEN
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

    -- The GSTIN on the bill: what the caller saw, else the supplier on file.
    v_supplier_gstin := upper(regexp_replace(COALESCE(NULLIF(trim(p_supplier_gstin), ''), v_supplier_gstin, ''), '\s', '', 'g'));
    IF v_supplier_gstin !~ '^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z][0-9A-Z]Z[0-9A-Z]$' THEN
      v_supplier_gstin := NULL;
    END IF;

    -- Same rule as gstDocument.resolveRegistrationType on the web. Read
    -- through to_jsonb because gst_registration_type is not on production
    -- yet (it ships with the invoice-compliance work); absent reads as NULL.
    SELECT upper(COALESCE(to_jsonb(bp) ->> 'gst_registration_type', '')),
           upper(COALESCE(bp.tax_mode, '')), trim(COALESCE(bp.gst_no, ''))
      INTO v_reg, v_mode, v_shop_gstin
      FROM public.business_profile bp WHERE bp.tenant_id = v_tenant_id
     ORDER BY bp.updated_at DESC NULLS LAST LIMIT 1;
    IF COALESCE(v_reg, '') NOT IN ('REGULAR', 'COMPOSITION', 'UNREGISTERED') THEN
      v_reg := CASE WHEN COALESCE(v_mode, '') = 'NONE' OR COALESCE(v_shop_gstin, '') = '' THEN 'UNREGISTERED' ELSE 'REGULAR' END;
    END IF;
    v_itc := COALESCE(p_itc_eligible, TRUE) AND v_reg = 'REGULAR' AND v_supplier_gstin IS NOT NULL;
  ELSE
    v_supplier_gstin := NULL;
    v_itc := NULL;
  END IF;

  -- product_id dropped from this INSERT: linked_product_id is the only
  -- product reference now.
  INSERT INTO public.purchases (
    id, total_amount, date, linked_product_id,
    supplier_id, supplier_name, payment_type, notes, quantity, tenant_id, status, bill_no, paid_amount,
    taxable_amount, tax_rate, cgst_amount, sgst_amount, igst_amount, itc_eligible, supplier_gstin, place_of_supply
  )
  VALUES (
    p_id, p_total_amount, p_date, p_product_id,
    p_supplier_id, v_supplier_name, p_payment_type, p_notes, p_quantity, v_tenant_id, 'RECEIVED', p_bill_no, CASE WHEN p_paid_amount IS NOT NULL THEN GREATEST(0, LEAST(p_paid_amount, p_total_amount)) WHEN UPPER(COALESCE(p_payment_type, '')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL') THEN 0 ELSE p_total_amount END,
    CASE WHEN v_has_tax THEN round(p_taxable_amount, 2) END,
    CASE WHEN v_has_tax THEN p_tax_rate END,
    CASE WHEN v_has_tax THEN round(COALESCE(p_cgst_amount, 0), 2) END,
    CASE WHEN v_has_tax THEN round(COALESCE(p_sgst_amount, 0), 2) END,
    CASE WHEN v_has_tax THEN round(COALESCE(p_igst_amount, 0), 2) END,
    v_itc,
    v_supplier_gstin,
    CASE WHEN v_has_tax THEN NULLIF(trim(p_place_of_supply), '') END
  );

  IF p_product_id IS NOT NULL AND p_quantity > 0 THEN
    -- Stock cost: the line amount as sent, per unit. Unchanged by the tax.
    v_unit_cost := p_total_amount::numeric / p_quantity::numeric;
    BEGIN
      v_received_date := p_date::date;
    EXCEPTION WHEN OTHERS THEN
      v_received_date := CURRENT_DATE;
    END;

    INSERT INTO public.product_batches
      (tenant_id, product_id, purchase_id, supplier_id, received_date,
       unit_cost, qty_received, qty_remaining, note)
    VALUES
      (v_tenant_id, p_product_id, p_id, p_supplier_id, v_received_date,
       ROUND(v_unit_cost, 4), p_quantity, p_quantity, p_notes);

    PERFORM public.recompute_product_cost(v_tenant_id, p_product_id);
  END IF;

  IF p_product_id IS NOT NULL AND v_target_location IS NOT NULL THEN
    PERFORM public.adjust_inventory_atomic(
        p_product_id,
        v_target_location,
        p_quantity,
        'Purchase: ' || p_id,
        p_user_id,
        v_tenant_id
    );
  END IF;

  IF (p_total_amount - (CASE WHEN p_paid_amount IS NOT NULL THEN GREATEST(0, LEAST(p_paid_amount, p_total_amount)) WHEN UPPER(COALESCE(p_payment_type, '')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL') THEN 0 ELSE p_total_amount END)) > 0 THEN
    UPDATE public.suppliers
       SET balance = COALESCE(balance, 0) + (p_total_amount - (CASE WHEN p_paid_amount IS NOT NULL THEN GREATEST(0, LEAST(p_paid_amount, p_total_amount)) WHEN UPPER(COALESCE(p_payment_type, '')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL') THEN 0 ELSE p_total_amount END))
     WHERE id = p_supplier_id
       AND tenant_id = v_tenant_id;
  END IF;
END;
$function$;

-- The old signatures. Left in place, every call that omits the new
-- parameters matches two functions: "function process_purchase is not unique".
DROP FUNCTION IF EXISTS public.process_purchase(
  text, text, numeric, numeric, text, text, text, text, text, uuid, uuid, text);
DROP FUNCTION IF EXISTS public.process_purchase(
  text, text, numeric, numeric, text, text, text, text, text, uuid, uuid, text, numeric);

-- Production's grants on the 13-argument function: authenticated and
-- service_role only.
REVOKE ALL ON FUNCTION public.process_purchase(
  text, text, numeric, numeric, text, text, text, text, text, uuid, uuid, text, numeric,
  numeric, numeric, numeric, numeric, numeric, boolean, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.process_purchase(
  text, text, numeric, numeric, text, text, text, text, text, uuid, uuid, text, numeric,
  numeric, numeric, numeric, numeric, numeric, boolean, text, text) TO authenticated, service_role;

DO $chk$
DECLARE v_n int;
BEGIN
  SELECT count(*) INTO v_n FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'process_purchase';
  IF v_n <> 1 THEN
    RAISE EXCEPTION 'expected exactly one process_purchase, found % - overloads break every caller', v_n;
  END IF;
END $chk$;

-- ── 3. edit_purchase clears tax that no longer fits the line ──────────────
--
-- Patched from the live definition (same on dev and production at the time
-- of writing, md5 d4c33f751213a1fa0eb24adbb452783d) rather than retyped.
-- Aborts if the SET list it extends is not there.

DO $mig$
DECLARE
  v_def text;
  v_new text;
  v_old text := $x$         notes             = p_notes
   WHERE id = p_purchase_id AND tenant_id = p_tenant_id;$x$;
  v_clear text := $x$         notes             = p_notes,
         -- A saved tax split that no longer matches the line is dropped:
         -- the line reads "rate not recorded" until it is saved with tax.
         taxable_amount = CASE WHEN total_amount IS DISTINCT FROM p_total_amount OR supplier_id IS DISTINCT FROM p_supplier_id OR linked_product_id IS DISTINCT FROM p_product_id THEN NULL ELSE taxable_amount END,
         tax_rate       = CASE WHEN total_amount IS DISTINCT FROM p_total_amount OR supplier_id IS DISTINCT FROM p_supplier_id OR linked_product_id IS DISTINCT FROM p_product_id THEN NULL ELSE tax_rate END,
         cgst_amount    = CASE WHEN total_amount IS DISTINCT FROM p_total_amount OR supplier_id IS DISTINCT FROM p_supplier_id OR linked_product_id IS DISTINCT FROM p_product_id THEN NULL ELSE cgst_amount END,
         sgst_amount    = CASE WHEN total_amount IS DISTINCT FROM p_total_amount OR supplier_id IS DISTINCT FROM p_supplier_id OR linked_product_id IS DISTINCT FROM p_product_id THEN NULL ELSE sgst_amount END,
         igst_amount    = CASE WHEN total_amount IS DISTINCT FROM p_total_amount OR supplier_id IS DISTINCT FROM p_supplier_id OR linked_product_id IS DISTINCT FROM p_product_id THEN NULL ELSE igst_amount END,
         itc_eligible   = CASE WHEN total_amount IS DISTINCT FROM p_total_amount OR supplier_id IS DISTINCT FROM p_supplier_id OR linked_product_id IS DISTINCT FROM p_product_id THEN NULL ELSE itc_eligible END,
         supplier_gstin = CASE WHEN total_amount IS DISTINCT FROM p_total_amount OR supplier_id IS DISTINCT FROM p_supplier_id OR linked_product_id IS DISTINCT FROM p_product_id THEN NULL ELSE supplier_gstin END
   WHERE id = p_purchase_id AND tenant_id = p_tenant_id;$x$;
BEGIN
  SELECT pg_get_functiondef(p.oid) INTO v_def
    FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = 'public' AND p.proname = 'edit_purchase'
     AND pg_get_function_identity_arguments(p.oid) =
       'p_purchase_id text, p_tenant_id uuid, p_product_id text, p_supplier_id text, p_quantity numeric, p_total_amount numeric, p_unit_cost numeric, p_payment_type text, p_date text, p_notes text, p_user_id text, p_account_id text';
  IF v_def IS NULL THEN
    RAISE EXCEPTION 'edit_purchase (12 args) not found - aborting';
  END IF;
  IF position('taxable_amount' in v_def) > 0 THEN
    RETURN;  -- already patched
  END IF;
  IF position(v_old in v_def) = 0 THEN
    RAISE EXCEPTION 'edit_purchase SET list not found - definition changed, aborting';
  END IF;
  v_new := replace(v_def, v_old, v_clear);
  EXECUTE v_new;  -- CREATE OR REPLACE, same signature: grants, volatility and security kept
END $mig$;

NOTIFY pgrst, 'reload schema';
