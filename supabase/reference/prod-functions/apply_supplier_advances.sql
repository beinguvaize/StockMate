CREATE OR REPLACE FUNCTION public.apply_supplier_advances(p_tenant_id uuid, p_supplier_id text)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_applied numeric := 0;
  v_left    numeric;
  v_take    numeric;
  v_n       int;
  adv       record;
  bill      record;
BEGIN
  IF p_tenant_id IS NULL OR p_supplier_id IS NULL THEN RETURN 0; END IF;

  -- Oldest advance first, so the earliest money is used up first.
  FOR adv IN
    SELECT id, amount, payment_method, date, supplier_name
      FROM public.supplier_payments
     WHERE tenant_id = p_tenant_id AND supplier_id = p_supplier_id
       AND purchase_id IS NULL AND deleted_at IS NULL
       AND COALESCE(amount,0) > 0.005
     ORDER BY date ASC, id ASC
  LOOP
    v_left := adv.amount;
    v_n    := 0;

    FOR bill IN
      SELECT id, total_amount, COALESCE(paid_amount,0) AS paid
        FROM public.purchases
       WHERE tenant_id = p_tenant_id AND supplier_id = p_supplier_id
         AND deleted_at IS NULL
         AND UPPER(COALESCE(payment_type,'')) IN ('CREDIT','UDHAAR','POST-CAPITAL')
         AND (total_amount - COALESCE(paid_amount,0)) > 0.005
       ORDER BY date ASC, created_at ASC
    LOOP
      EXIT WHEN v_left <= 0.005;
      v_take := LEAST(v_left, bill.total_amount - bill.paid);

      -- Record where this slice of the advance landed, keeping the original
      -- row's id visible so the trail from advance to bill stays readable.
      INSERT INTO public.supplier_payments
        (id, tenant_id, supplier_id, supplier_name, amount, payment_method,
         date, reference_no, note, purchase_id)
      VALUES
        (adv.id || '-APP' || v_n, p_tenant_id, p_supplier_id, adv.supplier_name,
         v_take, adv.payment_method, adv.date, NULL,
         'Applied from advance ' || adv.id, bill.id);

      UPDATE public.purchases
         SET paid_amount = COALESCE(paid_amount,0) + v_take, updated_at = now()
       WHERE id = bill.id AND tenant_id = p_tenant_id;

      v_left    := v_left - v_take;
      v_applied := v_applied + v_take;
      v_n       := v_n + 1;
    END LOOP;

    IF v_n > 0 THEN
      IF v_left <= 0.005 THEN
        -- Fully consumed. Soft delete, never hard: the allocation rows carry
        -- the same money and this row is the receipt it came from.
        UPDATE public.supplier_payments
           SET deleted_at = now()
         WHERE id = adv.id AND tenant_id = p_tenant_id;
      ELSE
        UPDATE public.supplier_payments
           SET amount = v_left
         WHERE id = adv.id AND tenant_id = p_tenant_id;
      END IF;
    END IF;
  END LOOP;

  RETURN v_applied;
END $function$
