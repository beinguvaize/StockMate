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
END $function$
