CREATE OR REPLACE FUNCTION public.edit_supplier_payment(p_tenant_id uuid, p_payment_id text, p_amount numeric, p_method text DEFAULT NULL::text, p_date date DEFAULT NULL::date, p_reference_no text DEFAULT NULL::text, p_note text DEFAULT NULL::text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_supplier text;
  v_method   text;
  v_date     date;
  v_new_id   text;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF p_amount IS NULL OR p_amount <= 0 THEN
    RAISE EXCEPTION 'Amount must be positive';
  END IF;

  -- Read the original before it goes, so unchanged fields carry over.
  SELECT supplier_id, payment_method, date
    INTO v_supplier, v_method, v_date
  FROM public.supplier_payments
  WHERE tenant_id = p_tenant_id AND id = p_payment_id AND deleted_at IS NULL;

  IF v_supplier IS NULL THEN
    RAISE EXCEPTION 'Payment % not found, or already deleted', p_payment_id;
  END IF;

  PERFORM public.delete_supplier_payment(p_tenant_id, p_payment_id);

  -- New id: the edit is a different handover from the one just reversed, and
  -- reusing the old id would collide with the soft-deleted rows.
  v_new_id := 'SUPP-' || upper(substr(md5(random()::text || clock_timestamp()::text), 1, 8));

  PERFORM public.settle_supplier_payment(
    v_new_id, p_tenant_id, v_supplier, p_amount,
    COALESCE(p_method, v_method), COALESCE(p_date, v_date),
    p_reference_no, p_note);

  RETURN v_new_id;
END $function$
