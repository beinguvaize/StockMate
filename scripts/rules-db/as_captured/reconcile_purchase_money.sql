CREATE OR REPLACE FUNCTION public.reconcile_purchase_money(p_purchase_id text, p_tenant_id uuid, p_old_total numeric, p_old_payment_type text, p_old_supplier_id text, p_account_id text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
  IF NOT (is_global_admin() OR p_tenant_id = current_tenant_id()) THEN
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

  IF p_account_id IS NOT NULL THEN
    IF NOT v_was_credit AND NOT v_is_credit THEN
      v_delta := v_new_total - p_old_total;
      v_dir   := CASE WHEN v_delta > 0 THEN 'OUT' ELSE 'IN' END;
      v_amt   := ABS(v_delta);
      v_note  := v_note || ': amount ' || p_old_total || ' -> ' || v_new_total;
    ELSIF NOT v_was_credit AND v_is_credit THEN
      v_dir  := 'IN';   v_amt := p_old_total;
      v_note := v_note || ': switched to credit, reversing cash paid';
    ELSIF v_was_credit AND NOT v_is_credit THEN
      v_dir  := 'OUT';  v_amt := v_new_total;
      v_note := v_note || ': switched from credit, recording cash paid';
    ELSE
      v_amt := 0;
    END IF;

    IF v_amt > 0 THEN
      INSERT INTO public.account_transactions
        (id, tenant_id, account_id, date, direction, amount, mode, ref_type, ref_id, note)
      VALUES
        (gen_random_uuid()::text, p_tenant_id, p_account_id, CURRENT_DATE,
         v_dir, v_amt, v_new_type, 'PURCHASE_EDIT', p_purchase_id, v_note);
    END IF;
  END IF;
END;
$function$
