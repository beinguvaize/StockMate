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
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF p_bill_id IS NULL OR p_lines IS NULL OR jsonb_array_length(p_lines) = 0 THEN
    RAISE EXCEPTION 'edit_purchase_bill needs a bill and at least one line';
  END IF;

  -- same_document_waits (20270274): every line of the bill by its id, then the stock row of every
  -- item on it now or after this edit and the item, in the sale's order (20270262).
  PERFORM 1 FROM public.purchases z
   WHERE z.tenant_id = p_tenant_id AND z.bill_id = p_bill_id AND z.deleted_at IS NULL
   ORDER BY z.id COLLATE "C" FOR UPDATE;
  -- sums_after_the_wait (20270277): and before the stock, the bills that sold from any of its lines
  PERFORM public._hold_bills_of_purchases(p_tenant_id, ARRAY(SELECT z.id FROM public.purchases z
    WHERE z.tenant_id = p_tenant_id AND z.bill_id = p_bill_id AND z.deleted_at IS NULL));
  DECLARE v_lock text;
  BEGIN
    FOR v_lock IN 
      SELECT x.id FROM (
        SELECT z.linked_product_id AS id FROM public.purchases z WHERE z.tenant_id = p_tenant_id AND z.bill_id = p_bill_id AND z.deleted_at IS NULL
        UNION ALL
        SELECT e ->> 'product_id' FROM jsonb_array_elements(p_lines) e
      ) x WHERE x.id IS NOT NULL GROUP BY x.id ORDER BY x.id COLLATE "C" LOOP
      PERFORM 1 FROM public.inventory_balances
        WHERE product_id = v_lock AND location_id::text IN (SELECT b.warehouse_id::text FROM public.product_batches b WHERE b.tenant_id = p_tenant_id AND b.purchase_id IN (SELECT z.id FROM public.purchases z WHERE z.tenant_id = p_tenant_id AND z.bill_id = p_bill_id)
              UNION ALL (SELECT id::text FROM public.inventory_locations WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE' LIMIT 1))
        ORDER BY location_id FOR UPDATE;
      PERFORM 1 FROM public.products WHERE id = v_lock FOR NO KEY UPDATE;
    END LOOP;
  END;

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
      p_place_of_supply:= NULLIF(v_line->>'place_of_supply',''),
      -- 20270163: the bill's choice and the round-off on the line that
      -- carries it. Not sent (older apps): kept as saved.
      p_round_off      := NULLIF(v_line->>'round_off','')::numeric,
      p_prices_include_gst := NULLIF(v_line->>'prices_include_gst','')::boolean
    );
    v_count := v_count + 1;
  END LOOP;

  -- bill_no is bill-level and edit_purchase does not carry it. Keep the lines on
  -- one bill explicitly: the header moved for all of them together, so the
  -- grouping must not be re-derived from the new values.
  UPDATE public.purchases
     SET bill_no = NULLIF(p_bill_no, ''), bill_id = p_bill_id, updated_at = now()
   WHERE tenant_id = p_tenant_id AND bill_id = p_bill_id AND deleted_at IS NULL;

  -- A bill's round-offs add to at most 1.00 either way (20270163).
  IF abs((SELECT COALESCE(sum(round_off), 0) FROM public.purchases
           WHERE tenant_id = p_tenant_id AND bill_id = p_bill_id AND deleted_at IS NULL)) > 1.00 THEN
    RAISE EXCEPTION 'PURCHASE_ROUND_OFF_TOO_BIG: this bill''s round-offs add to more than 1.00 either way';
  END IF;

  RETURN jsonb_build_object('bill_id', p_bill_id, 'lines_updated', v_count);
END $function$
