CREATE OR REPLACE FUNCTION public.reconcile_purchase_money(p_purchase_id text, p_tenant_id uuid, p_old_total numeric, p_old_payment_type text, p_old_supplier_id text, p_account_id text DEFAULT NULL::text, p_paid_account_id text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_new_total    numeric;
  v_new_type     text;
  v_new_supplier text;
  v_paid         numeric;
  v_was_credit   boolean;
  v_is_credit    boolean;
  v_delta        numeric;
  v_dir          text;
  v_amt          numeric;
  v_note         text;
  v_rest         numeric;
  v_rest_id      text;
  v_n            int;
  v_name         text;
  v_row          public.purchases;
  v_paid_acc     text;
  v_sp           record;
BEGIN
  IF NOT (is_global_admin() OR p_tenant_id = current_tenant_id()) THEN
    RAISE EXCEPTION 'Not authorised for tenant %', p_tenant_id;
  END IF;

  SELECT COALESCE(amount_owed, total_amount), payment_type, supplier_id, COALESCE(paid_amount, 0)
    INTO v_new_total, v_new_type, v_new_supplier, v_paid
  FROM public.purchases
  WHERE id = p_purchase_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;

  IF v_new_total IS NULL THEN
    RAISE EXCEPTION 'Purchase % not found for tenant %', p_purchase_id, p_tenant_id;
  END IF;

  v_was_credit := UPPER(COALESCE(p_old_payment_type,'')) IN ('CREDIT','UDHAAR','POST-CAPITAL');
  v_is_credit  := UPPER(COALESCE(v_new_type,''))         IN ('CREDIT','UDHAAR','POST-CAPITAL');

  -- The exact account the bill's money leaves from (20261209), when the edit
  -- names one. Checked first, so a wrong account refuses the whole edit.
  --   paid now: the bill's own account (its OUT is restated by its trigger:
  --             the old OUT goes, the new one is posted once) and any live
  --             <line>-REST row, which moves the same way;
  --   credit:   the money paid with it, <line>-PAY, if there is any.
  -- An account the line already has changes nothing, so a retry is a no-op.
  -- None named: everything stays where it is, exactly as before.
  v_paid_acc := NULLIF(trim(COALESCE(p_paid_account_id, '')), '');
  IF v_paid_acc IS NOT NULL THEN
    IF NOT v_is_credit THEN
      PERFORM public.purchase_paid_account(p_tenant_id, v_new_type, v_paid_acc, true);
      UPDATE public.purchases SET paid_account_id = v_paid_acc
       WHERE id = p_purchase_id AND tenant_id = p_tenant_id
         AND paid_account_id IS DISTINCT FROM v_paid_acc;
      FOR v_sp IN SELECT id, payment_method FROM public.supplier_payments
                   WHERE tenant_id = p_tenant_id AND purchase_id = p_purchase_id AND deleted_at IS NULL
                     AND id LIKE p_purchase_id || '-REST%' AND account_id IS DISTINCT FROM v_paid_acc LOOP
        PERFORM public.purchase_paid_account(p_tenant_id, v_sp.payment_method, v_paid_acc, true);
        UPDATE public.supplier_payments SET account_id = v_paid_acc, updated_at = now()
         WHERE tenant_id = p_tenant_id AND id = v_sp.id;
      END LOOP;
    ELSE
      FOR v_sp IN SELECT id, payment_method FROM public.supplier_payments
                   WHERE tenant_id = p_tenant_id AND id = p_purchase_id || '-PAY' AND deleted_at IS NULL
                     AND account_id IS DISTINCT FROM v_paid_acc LOOP
        PERFORM public.purchase_paid_account(p_tenant_id, v_sp.payment_method, v_paid_acc, true);
        UPDATE public.supplier_payments SET account_id = v_paid_acc, updated_at = now()
         WHERE tenant_id = p_tenant_id AND id = v_sp.id;
      END LOOP;
    END IF;
  END IF;

  IF v_new_total = p_old_total
     AND v_was_credit = v_is_credit
     AND v_new_supplier IS NOT DISTINCT FROM p_old_supplier_id THEN
    RETURN;
  END IF;

  v_note := 'Purchase ' || p_purchase_id || ' edited';

  -- ── credit -> paid now: pay the rest (owner decision 28 Nov 2026) ──────
  -- Only what was still unpaid on the line goes out, once, as a supplier
  -- payment (<line>-REST) whose own triggers post the OUT and the journal.
  -- The supplier's balance drops by what this line still owed under its old
  -- figure, which is all this line was adding to it.
  IF v_was_credit AND NOT v_is_credit THEN
    IF p_old_supplier_id IS NOT NULL THEN
      UPDATE public.suppliers SET balance = COALESCE(balance,0) - GREATEST(0, p_old_total - v_paid)
       WHERE id = p_old_supplier_id AND tenant_id = p_tenant_id;
    END IF;
    v_rest := round(v_new_total - v_paid, 2);
    IF v_rest > 0.005 THEN
      -- A fixed id per switch: <line>-REST, then -REST2, ... if a line is
      -- switched back and forth (an earlier one may be soft-deleted).
      SELECT count(*) INTO v_n FROM public.supplier_payments
       WHERE tenant_id = p_tenant_id AND id LIKE p_purchase_id || '-REST%';
      v_rest_id := p_purchase_id || '-REST' || CASE WHEN v_n = 0 THEN '' ELSE (v_n + 1)::text END;
      SELECT name INTO v_name FROM public.suppliers WHERE id = v_new_supplier AND tenant_id = p_tenant_id;
      INSERT INTO public.supplier_payments
        (id, tenant_id, supplier_id, supplier_name, amount, payment_method, date, note, purchase_id, account_id)
      VALUES
        (v_rest_id, p_tenant_id, COALESCE(v_new_supplier, ''), v_name, v_rest,
         UPPER(COALESCE(NULLIF(v_new_type, ''), 'CASH')), CURRENT_DATE,
         'Rest paid: bill changed to ' || UPPER(COALESCE(v_new_type, 'CASH')), p_purchase_id,
         v_paid_acc);
    END IF;
    UPDATE public.purchases SET paid_amount = v_new_total
     WHERE id = p_purchase_id AND tenant_id = p_tenant_id;
    -- The type switch already fired the purchase's own triggers before the
    -- rest was recorded: restate both now that the line is carried by its
    -- payments (purchase_cash_at_bill = 0), so the OUT is not doubled.
    DELETE FROM public.account_transactions
     WHERE ref_type = 'PURCHASE' AND ref_id = p_purchase_id AND tenant_id = p_tenant_id;
    SELECT * INTO v_row FROM public.purchases WHERE id = p_purchase_id AND tenant_id = p_tenant_id;
    PERFORM public.gl_post_purchase_row(v_row);
    RETURN;
  END IF;

  IF v_was_credit AND v_is_credit
     AND v_new_supplier IS NOT DISTINCT FROM p_old_supplier_id THEN
    UPDATE public.suppliers SET balance = COALESCE(balance,0) + (v_new_total - p_old_total)
     WHERE id = v_new_supplier AND tenant_id = p_tenant_id;
  ELSE
    IF v_was_credit AND p_old_supplier_id IS NOT NULL THEN
      UPDATE public.suppliers SET balance = COALESCE(balance,0) - p_old_total
       WHERE id = p_old_supplier_id AND tenant_id = p_tenant_id;
    END IF;
    IF v_is_credit AND v_new_supplier IS NOT NULL THEN
      UPDATE public.suppliers SET balance = COALESCE(balance,0) + v_new_total
       WHERE id = v_new_supplier AND tenant_id = p_tenant_id;
    END IF;
  END IF;

  -- The purchase's own trigger has already restated its cash OUT for this
  -- edit (amount, or the switch to credit). A PURCHASE_EDIT row on top of
  -- that moved the money a second time. It is written only where that
  -- trigger stands aside: a bill on the legacy bill-grain ledger.
  IF p_account_id IS NOT NULL AND public.purchase_ledger_bill_grain(p_tenant_id, p_purchase_id) THEN
    IF NOT v_was_credit AND NOT v_is_credit THEN
      v_delta := v_new_total - p_old_total;
      v_dir   := CASE WHEN v_delta > 0 THEN 'OUT' ELSE 'IN' END;
      v_amt   := ABS(v_delta);
      v_note  := v_note || ': amount ' || p_old_total || ' -> ' || v_new_total;
    ELSIF NOT v_was_credit AND v_is_credit THEN
      v_dir  := 'IN';   v_amt := p_old_total;
      v_note := v_note || ': switched to credit, reversing cash paid';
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
