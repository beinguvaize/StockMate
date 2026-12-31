CREATE OR REPLACE FUNCTION public.reconcile_purchase_money(p_purchase_id text, p_tenant_id uuid, p_old_total numeric, p_old_payment_type text, p_old_supplier_id text, p_account_id text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- purchase_posts_what_was_paid (20270108)
-- purchase_edit_posts_once (20270112)
DECLARE
  v_new_total    numeric;
  v_new_type     text;
  v_new_supplier text;
  v_was_credit   boolean;
  v_is_credit    boolean;
  v_paid_rows    numeric;
  v_delta        numeric;
  v_dir          text;
  v_amt          numeric;
  v_note         text;
BEGIN
  IF NOT (is_global_admin() OR COALESCE(p_tenant_id = current_tenant_id(), false)) THEN
    RAISE EXCEPTION 'Not authorised for tenant %', p_tenant_id;
  END IF;

  SELECT total_amount, payment_type, supplier_id
    INTO v_new_total, v_new_type, v_new_supplier
  FROM public.purchases
  WHERE id = p_purchase_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;

  IF v_new_total IS NULL THEN
    RAISE EXCEPTION 'Purchase % not found for tenant %', p_purchase_id, p_tenant_id;
  END IF;

  v_was_credit := UPPER(COALESCE(p_old_payment_type,'')) IN ('CREDIT','UDHAAR','POST-CAPITAL');
  v_is_credit  := UPPER(COALESCE(v_new_type,''))         IN ('CREDIT','UDHAAR','POST-CAPITAL');

  IF v_new_total = p_old_total
     AND v_was_credit = v_is_credit
     AND v_new_supplier IS NOT DISTINCT FROM p_old_supplier_id THEN
    RETURN;
  END IF;

  SELECT COALESCE(SUM(amount), 0) INTO v_paid_rows
  FROM public.supplier_payments
  WHERE purchase_id = p_purchase_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;

  IF v_was_credit AND NOT v_is_credit AND v_paid_rows > 0.005 THEN
    RAISE EXCEPTION
      'This bill has % of payments recorded against it, so it cannot be changed to %. Delete those payments first if no money was actually handed over.',
      ROUND(v_paid_rows, 2), UPPER(COALESCE(v_new_type,'CASH'));
  END IF;

  v_note := 'Purchase ' || p_purchase_id || ' edited';

  IF NOT v_was_credit AND v_is_credit THEN
    UPDATE public.purchases SET paid_amount = 0, updated_at = now()
     WHERE id = p_purchase_id AND tenant_id = p_tenant_id;
  ELSIF v_was_credit AND NOT v_is_credit THEN
    UPDATE public.purchases SET paid_amount = v_new_total, updated_at = now()
     WHERE id = p_purchase_id AND tenant_id = p_tenant_id;
  ELSIF NOT v_was_credit AND NOT v_is_credit AND v_new_total <> p_old_total THEN
    -- A cash/UPI/bank line paid in full stays paid in full at its new total:
    -- the cash book posts what is paid (20270108), so paid must follow. A
    -- part-paid line keeps what was paid; the difference is owed.
    UPDATE public.purchases SET paid_amount = v_new_total, updated_at = now()
     WHERE id = p_purchase_id AND tenant_id = p_tenant_id
       AND COALESCE(paid_amount, p_old_total) >= p_old_total - 0.005;
  END IF;

  IF v_was_credit AND v_is_credit
     AND v_new_supplier IS NOT DISTINCT FROM p_old_supplier_id THEN
    UPDATE public.suppliers SET balance = COALESCE(balance,0) + (v_new_total - p_old_total)
     WHERE id = v_new_supplier AND tenant_id = p_tenant_id;
  ELSE
    IF v_was_credit AND p_old_supplier_id IS NOT NULL THEN
      UPDATE public.suppliers
         SET balance = COALESCE(balance,0) - GREATEST(0, p_old_total - v_paid_rows)
       WHERE id = p_old_supplier_id AND tenant_id = p_tenant_id;
    END IF;
    IF v_is_credit AND v_new_supplier IS NOT NULL THEN
      UPDATE public.suppliers
         SET balance = COALESCE(balance,0) + GREATEST(0, v_new_total - v_paid_rows)
       WHERE id = v_new_supplier AND tenant_id = p_tenant_id;
    END IF;
  END IF;

  -- p_account_id is accepted and ignored (20270112). This block used to
  -- insert the change as a PURCHASE_EDIT entry, but the purchase's own ledger
  -- trigger (post_purchase_to_ledger) has already restated the line at its
  -- new figure by the time this runs, so every edit sent with an account
  -- (the web bill edit always sends one) posted the change twice.
END;
$function$
