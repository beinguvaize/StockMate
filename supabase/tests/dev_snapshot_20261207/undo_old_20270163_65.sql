-- DEV ONLY (tiywdsbaymrnqmlkxupj), 7 Dec 2026: take DEV back to production's
-- baseline before 20270163 / 20270165, so the revised files (one cost rule)
-- are applied to DEV exactly as production will receive them. Production has
-- neither applied; never run this there. Bodies are production's, the same
-- text the md5-checked levelling used; the revised 20270163 refuses to run
-- unless every one of them hashes as production's does.

-- ── undo 20270165 ──────────────────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.gl_post_purchase_row(p purchases)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- purchase_posts_what_was_paid (20270108)
DECLARE
  v_total numeric := COALESCE(p.total_amount, 0);
  v_journal_id uuid;
  v_paid numeric;
BEGIN
  PERFORM public.gl_drop_source_journal(p.tenant_id, 'PURCHASE', p.id::text);
  IF p.deleted_at IS NOT NULL OR v_total = 0 THEN
    RETURN;
  END IF;
  INSERT INTO public.gl_journals (tenant_id, date, reference_type, reference_id, description)
  VALUES (p.tenant_id, public.gl_txn_date(p.date, COALESCE(p.created_at::date, CURRENT_DATE)),
          'PURCHASE', p.id::text, 'Stock purchase')
  RETURNING id INTO v_journal_id;
  INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, debit)
  VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '1200'), v_total);
  IF v_total < 0 THEN
    -- A negative line: as before, one credit line.
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p.tenant_id, v_journal_id,
            public.gl_account_id(p.tenant_id, CASE WHEN public.gl_is_credit_purchase(p.payment_type) THEN '2000' ELSE '1000' END),
            v_total);
    RETURN;
  END IF;
  -- Cash for what was paid at the counter (the same figure the cash book
  -- posts), Payables for the rest. Later payments post Dr 2000 / Cr 1000 on
  -- their own journal (gl_post_supplier_payment_row).
  v_paid := public.purchase_paid_at_counter(p.tenant_id, p.id, p.total_amount, p.paid_amount, p.payment_type);
  IF v_paid > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '1000'), v_paid);
  END IF;
  IF v_total - v_paid > 0 THEN
    INSERT INTO public.gl_lines (tenant_id, journal_id, account_id, credit)
    VALUES (p.tenant_id, v_journal_id, public.gl_account_id(p.tenant_id, '2000'), v_total - v_paid);
  END IF;
END
$function$;
CREATE OR REPLACE FUNCTION public.gl_post_purchases()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- purchase_posts_what_was_paid (20270108)
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;
  IF TG_OP = 'DELETE' THEN
    PERFORM public.gl_drop_source_journal(OLD.tenant_id, 'PURCHASE', OLD.id::text);
    RETURN OLD;
  END IF;
  IF TG_OP = 'UPDATE'
     AND NEW.total_amount IS NOT DISTINCT FROM OLD.total_amount
     AND NEW.date         IS NOT DISTINCT FROM OLD.date
     AND NEW.payment_type IS NOT DISTINCT FROM OLD.payment_type
     AND (NEW.deleted_at IS NULL) = (OLD.deleted_at IS NULL)
     -- paid_amount counts, but only when the Cash credit would change (see
     -- post_purchase_to_ledger): a payment against the line changes nothing.
     AND (NEW.paid_amount IS NOT DISTINCT FROM OLD.paid_amount
          OR NEW.deleted_at IS NOT NULL
          OR abs(COALESCE((SELECT SUM(l.credit)
                             FROM public.gl_lines l
                             JOIN public.gl_journals j ON j.id = l.journal_id
                            WHERE j.tenant_id = NEW.tenant_id AND j.reference_type = 'PURCHASE'
                              AND j.reference_id = NEW.id::text
                              AND l.account_id = public.gl_account_id(NEW.tenant_id, '1000')), 0)
                 - public.purchase_paid_at_counter(NEW.tenant_id, NEW.id, NEW.total_amount, NEW.paid_amount, NEW.payment_type)) <= 0.005)
  THEN
    RETURN NEW;
  END IF;
  PERFORM public.gl_post_purchase_row(NEW);
  RETURN NEW;
END
$function$;
CREATE OR REPLACE FUNCTION public.seed_tenant_chart_of_accounts()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
BEGIN
    INSERT INTO gl_accounts (tenant_id, code, name, type, category, normal_balance) VALUES
        (NEW.id, '1000', 'Cash & Bank', 'ASSET', 'Current Assets', 'DEBIT'),
        (NEW.id, '1100', 'Accounts Receivable', 'ASSET', 'Current Assets', 'DEBIT'),
        (NEW.id, '1200', 'Inventory', 'ASSET', 'Current Assets', 'DEBIT'),
        (NEW.id, '1300', 'Staff Advances', 'ASSET', 'Current Assets', 'DEBIT'),
        (NEW.id, '1500', 'Fixed Assets (Vehicles)', 'ASSET', 'Non-Current Assets', 'DEBIT'),
        (NEW.id, '2000', 'Accounts Payable', 'LIABILITY', 'Current Liabilities', 'CREDIT'),
        (NEW.id, '2100', 'Accrued Payroll', 'LIABILITY', 'Current Liabilities', 'CREDIT'),
        (NEW.id, '2200', 'Tax Payable (GST)', 'LIABILITY', 'Current Liabilities', 'CREDIT'),
        (NEW.id, '3000', 'Owner Equity', 'EQUITY', 'Equity', 'CREDIT'),
        (NEW.id, '3100', 'Retained Earnings', 'EQUITY', 'Equity', 'CREDIT'),
        (NEW.id, '4000', 'Sales Revenue', 'REVENUE', 'Operating Revenue', 'CREDIT'),
        (NEW.id, '5000', 'Cost of Goods Sold', 'EXPENSE', 'Operating Expenses', 'DEBIT'),
        (NEW.id, '5100', 'Payroll Expense', 'EXPENSE', 'Operating Expenses', 'DEBIT'),
        (NEW.id, '5200', 'Operating Expenses', 'EXPENSE', 'Operating Expenses', 'DEBIT'),
        (NEW.id, '5300', 'Fleet & Logistics', 'EXPENSE', 'Operating Expenses', 'DEBIT');
    RETURN NEW;
END;
$function$;
SELECT public.gl_post_purchase_row(p) FROM public.purchases p
 WHERE EXISTS (SELECT 1 FROM public.gl_lines l JOIN public.gl_journals j ON j.id = l.journal_id
                WHERE j.tenant_id = p.tenant_id AND j.reference_type = 'PURCHASE'
                  AND j.reference_id = p.id::text AND l.account_id = public.gl_account_id(p.tenant_id, '1250'));
DELETE FROM public.gl_accounts a WHERE a.code = '1250'
   AND NOT EXISTS (SELECT 1 FROM public.gl_lines l WHERE l.account_id = a.id);
DROP FUNCTION public.gl_input_gst_account(uuid);

-- ── undo 20270163 (old version) ────────────────────────────────────────────
DROP FUNCTION public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text,numeric,boolean);
DROP FUNCTION public.edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text,numeric,boolean);
DROP FUNCTION public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text);
CREATE FUNCTION public.process_purchase(p_id text, p_product_id text, p_quantity numeric, p_total_amount numeric, p_supplier_id text, p_payment_type text, p_date text, p_notes text, p_user_id text, p_location_id uuid DEFAULT NULL::uuid, p_tenant_id uuid DEFAULT NULL::uuid, p_bill_no text DEFAULT NULL::text, p_paid_amount numeric DEFAULT NULL::numeric, p_taxable_amount numeric DEFAULT NULL::numeric, p_tax_rate numeric DEFAULT NULL::numeric, p_cgst_amount numeric DEFAULT NULL::numeric, p_sgst_amount numeric DEFAULT NULL::numeric, p_igst_amount numeric DEFAULT NULL::numeric, p_itc_eligible boolean DEFAULT NULL::boolean, p_supplier_gstin text DEFAULT NULL::text, p_place_of_supply text DEFAULT NULL::text) RETURNS void LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path TO 'public' AS $lvl$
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
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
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
$lvl$;
CREATE FUNCTION public.edit_purchase(p_purchase_id text, p_tenant_id uuid, p_product_id text, p_supplier_id text, p_quantity numeric, p_total_amount numeric, p_unit_cost numeric, p_payment_type text, p_date text, p_notes text, p_user_id text, p_account_id text DEFAULT NULL::text, p_taxable_amount numeric DEFAULT NULL::numeric, p_tax_rate numeric DEFAULT NULL::numeric, p_cgst_amount numeric DEFAULT NULL::numeric, p_sgst_amount numeric DEFAULT NULL::numeric, p_igst_amount numeric DEFAULT NULL::numeric, p_itc_eligible boolean DEFAULT NULL::boolean, p_supplier_gstin text DEFAULT NULL::text, p_place_of_supply text DEFAULT NULL::text) RETURNS void LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path TO 'public' AS $lvl$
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
  IF NOT (is_global_admin() OR COALESCE(p_tenant_id = current_tenant_id(), false)) THEN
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
$lvl$;
CREATE FUNCTION public.edit_purchase_bill(p_tenant_id uuid, p_bill_id text, p_supplier_id text, p_payment_type text, p_date text, p_bill_no text, p_lines jsonb, p_user_id text DEFAULT NULL::text, p_account_id text DEFAULT NULL::text) RETURNS jsonb LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path TO 'public' AS $lvl$
DECLARE
  v_line   jsonb;
  v_ids    text[];
  v_known  text[];
  v_count  integer := 0;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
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
END $lvl$;
REVOKE ALL ON FUNCTION public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text), public.edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text), public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text), public.reconcile_purchase_money(text,uuid,numeric,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.process_purchase(text,text,numeric,numeric,text,text,text,text,text,uuid,uuid,text,numeric,numeric,numeric,numeric,numeric,numeric,boolean,text,text), public.edit_purchase(text,uuid,text,text,numeric,numeric,numeric,text,text,text,text,text,numeric,numeric,numeric,numeric,numeric,boolean,text,text), public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text), public.reconcile_purchase_money(text,uuid,numeric,text,text,text) TO authenticated, service_role;
DROP FUNCTION public.purchase_line_stock_amount(uuid,numeric,numeric,boolean,numeric);
DROP FUNCTION public.shop_gst_registration(uuid);
UPDATE public.purchases SET round_off = 0 WHERE round_off IS DISTINCT FROM 0 AND round_off IS NOT NULL;
ALTER TABLE public.purchases DROP CONSTRAINT purchases_round_off_limit, DROP COLUMN prices_include_gst;
