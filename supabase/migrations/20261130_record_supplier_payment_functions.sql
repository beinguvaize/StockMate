-- Record the supplier payment functions as production runs them
-- ============================================================================
--
-- History, not a change. Several of these were edited on production through
-- apply_migration with no SQL kept in the repo (20260814 is a comment-only
-- file), so the repo could not say what settle_supplier_payment actually is.
-- These bodies were read from production's catalog (pg_get_functiondef) on
-- 28 Nov 2026 and are reproduced verbatim, together with production's grants,
-- volatility (all VOLATILE) and SECURITY DEFINER.
--
-- prosrc md5 on production at the time of reading:
--   apply_supplier_advances   c04bc460186e7ebf4f3b0fba68ee89d1
--   settle_supplier_payment   a443cc654c3956dcf547de9fc503593d
--   delete_supplier_payment   d0540dbe3ecebc31cbbfeee7f4e902c1
--   edit_supplier_payment     8184eb6c9250a7b37b0501429aa3b4f5
--   process_purchase_return   c86314054132a23ceafc04638ee4d5b0
--
-- Production proacl:
--   apply_supplier_advances   {postgres=X, service_role=X}           (no client)
--   the other four            {postgres=X, authenticated=X, service_role=X}
-- No PUBLIC, no anon. The REVOKE/GRANT lines below restate exactly that.
--
-- Idempotent: running it on production changes nothing. NOTE that 20261130_supplier_payment_safe_to_retry
-- (the replay guard) patches settle_supplier_payment after this file; re-running
-- this file alone later would strip that guard, so do not. Likewise
-- 20261130_supplier_payment_delete_exact_family replaces delete_supplier_payment.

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
;

CREATE OR REPLACE FUNCTION public.settle_supplier_payment(p_id text, p_tenant_id uuid, p_supplier_id text, p_amount numeric, p_method text DEFAULT 'CASH'::text, p_date date DEFAULT CURRENT_DATE, p_reference_no text DEFAULT NULL::text, p_note text DEFAULT NULL::text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_name text;
  v_remaining numeric := p_amount;
  v_apply numeric;
  v_due numeric;
  v_n int := 0;
  v_row_id text;
  r record;
begin
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  if p_amount is null or p_amount <= 0 then raise exception 'amount must be positive'; end if;

  -- Lock the supplier before anything reads their bills. Without this, two
  -- settlements read the same paid_amount and both allocate to the same bills.
  select name into v_name from public.suppliers
   where id = p_supplier_id and tenant_id = p_tenant_id
   for update;

  -- Spend what is already on account first. Without this a supplier could hold
  -- an unused advance while their newer bills sat open, which is exactly how
  -- HASSAN KOUSER's Rs 2,390 became stranded.
  perform public.apply_supplier_advances(p_tenant_id, p_supplier_id);

  -- Deliberately NOT clamped at zero: a payment beyond what is owed is an
  -- advance, and clamping destroyed one worth Rs 2,390.
  update public.suppliers
     set balance = coalesce(balance,0) - p_amount, updated_at = now()
   where id = p_supplier_id and tenant_id = p_tenant_id;

  -- FIFO: allocate to oldest unpaid credit purchases (one payment row per order)
  for r in
    select id, total_amount, coalesce(paid_amount,0) as paid
      from public.purchases
     where supplier_id = p_supplier_id and tenant_id = p_tenant_id and deleted_at is null
       and upper(coalesce(payment_type,'')) in ('CREDIT','UDHAAR','POST-CAPITAL')
       and (total_amount - coalesce(paid_amount,0)) > 0.005
     order by date asc, created_at asc
     for update
  loop
    exit when v_remaining <= 0.005;
    v_due   := r.total_amount - r.paid;
    v_apply := least(v_remaining, v_due);
    v_row_id := case when v_n = 0 then p_id else p_id || '-' || v_n end;
    insert into public.supplier_payments
      (id, tenant_id, supplier_id, supplier_name, amount, payment_method, date, reference_no, note, purchase_id)
    values (v_row_id, p_tenant_id, p_supplier_id, v_name, v_apply, p_method, p_date, p_reference_no, p_note, r.id);
    update public.purchases set paid_amount = coalesce(paid_amount,0) + v_apply, updated_at = now()
      where id = r.id and tenant_id = p_tenant_id;
    v_remaining := v_remaining - v_apply;
    v_n := v_n + 1;
  end loop;

  -- leftover (advance, or no open credit orders) -> single on-account row
  if v_remaining > 0.005 then
    v_row_id := case when v_n = 0 then p_id else p_id || '-' || v_n end;
    insert into public.supplier_payments
      (id, tenant_id, supplier_id, supplier_name, amount, payment_method, date, reference_no, note, purchase_id)
    values (v_row_id, p_tenant_id, p_supplier_id, v_name, v_remaining, p_method, p_date, p_reference_no, p_note, null);
  end if;
end $function$
;

CREATE OR REPLACE FUNCTION public.delete_supplier_payment(p_tenant_id uuid, p_payment_id text)
 RETURNS numeric
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_root  text;
  v_total numeric := 0;
  r       record;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  -- Root of whatever slice was handed in: strip -APPn, then a trailing -N.
  v_root := regexp_replace(regexp_replace(p_payment_id, '-APP[0-9]+$', ''), '-[0-9]+$', '');

  FOR r IN
    SELECT id, amount, supplier_id, purchase_id
    FROM public.supplier_payments
    WHERE tenant_id = p_tenant_id
      AND deleted_at IS NULL
      AND (id = v_root OR id LIKE v_root || '-%')
    FOR UPDATE
  LOOP
    UPDATE public.supplier_payments SET deleted_at = now()
     WHERE id = r.id AND tenant_id = p_tenant_id;

    IF r.purchase_id IS NOT NULL THEN
      UPDATE public.purchases
         SET paid_amount = GREATEST(0, COALESCE(paid_amount, 0) - r.amount),
             updated_at  = now()
       WHERE id = r.purchase_id AND tenant_id = p_tenant_id;
    END IF;

    UPDATE public.suppliers
       SET balance = COALESCE(balance, 0) + r.amount, updated_at = now()
     WHERE id = r.supplier_id AND tenant_id = p_tenant_id;

    v_total := v_total + r.amount;
  END LOOP;

  IF v_total = 0 THEN
    RAISE EXCEPTION 'Payment % not found, or already deleted', p_payment_id;
  END IF;

  RETURN v_total;
END $function$
;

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
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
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
;

CREATE OR REPLACE FUNCTION public.process_purchase_return(p_id text, p_tenant_id uuid, p_purchase_id text, p_supplier_id uuid, p_supplier_name text, p_product_id text, p_product_name text, p_quantity numeric, p_unit_price numeric, p_total_amount numeric, p_reason text, p_date date, p_location_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_target_location uuid := p_location_id;
  v_left            numeric := COALESCE(p_quantity, 0);
  v_available       numeric;
  v_take            numeric;
  r                 record;
BEGIN
  IF p_tenant_id <> public.current_tenant_id() AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF v_target_location IS NULL THEN
    SELECT id INTO v_target_location
    FROM public.inventory_locations
    WHERE tenant_id = p_tenant_id AND type = 'WAREHOUSE'
    ORDER BY created_at ASC NULLS LAST
    LIMIT 1;
  END IF;

  -- ── Batches ───────────────────────────────────────────────────────────────
  -- Prefer the batch this very purchase created; that is the stock being sent
  -- back. Fall back to oldest-first across the product only when the return is
  -- not tied to a purchase, which matches how FIFO consumes.
  IF p_product_id IS NOT NULL AND v_left > 0 THEN
    SELECT COALESCE(SUM(qty_remaining), 0) INTO v_available
    FROM public.product_batches
    WHERE tenant_id = p_tenant_id AND product_id = p_product_id
      AND deleted_at IS NULL
      AND (p_purchase_id IS NULL OR purchase_id = p_purchase_id);

    IF v_available < v_left THEN
      RAISE EXCEPTION
        'Cannot return % of %: only % remain%s from this purchase — the rest has already been sold',
        v_left, COALESCE(p_product_name, p_product_id), v_available,
        CASE WHEN v_available = 1 THEN '' ELSE '' END;
    END IF;

    FOR r IN
      SELECT id, qty_remaining
      FROM public.product_batches
      WHERE tenant_id = p_tenant_id AND product_id = p_product_id
        AND deleted_at IS NULL AND qty_remaining > 0
        AND (p_purchase_id IS NULL OR purchase_id = p_purchase_id)
      ORDER BY received_date ASC NULLS LAST, created_at ASC
      FOR UPDATE
    LOOP
      EXIT WHEN v_left <= 0;
      v_take := LEAST(r.qty_remaining, v_left);
      UPDATE public.product_batches
         SET qty_remaining = qty_remaining - v_take, updated_at = now()
       WHERE id = r.id;
      v_left := v_left - v_take;
    END LOOP;
  END IF;

  INSERT INTO public.purchase_returns (
    id, tenant_id, purchase_id, supplier_id, supplier_name,
    product_id, product_name, quantity, unit_price, total_amount, reason, date
  ) VALUES (
    p_id, p_tenant_id, p_purchase_id, p_supplier_id, p_supplier_name,
    p_product_id, p_product_name, p_quantity, p_unit_price, p_total_amount, p_reason, p_date
  );

  -- Goods went back, so we owe the supplier that much less. Without this the
  -- credit note reduces the bill due when it is offset while the balance stays
  -- put, and the two disagree from then on.
  UPDATE public.suppliers
     SET balance = COALESCE(balance,0) - COALESCE(p_total_amount,0),
         updated_at = now()
   WHERE id = p_supplier_id::text AND tenant_id = p_tenant_id;

  IF p_product_id IS NOT NULL AND p_quantity > 0 THEN
    -- products.stock is derived from inventory_balances by trg_sync_product_stock;
    -- a second writer here would double-count the movement.
    PERFORM public.adjust_inventory_atomic(
      p_product_id, v_target_location, -p_quantity,
      'Purchase Return: ' || p_id, NULL, p_tenant_id
    );
  END IF;
END;
$function$
;

-- Grants exactly as on production.
REVOKE ALL ON FUNCTION public.apply_supplier_advances(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.apply_supplier_advances(uuid, text) TO service_role;

REVOKE ALL ON FUNCTION public.settle_supplier_payment(text, uuid, text, numeric, text, date, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.settle_supplier_payment(text, uuid, text, numeric, text, date, text, text) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.delete_supplier_payment(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_supplier_payment(uuid, text) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.edit_supplier_payment(uuid, text, numeric, text, date, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.edit_supplier_payment(uuid, text, numeric, text, date, text, text) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.process_purchase_return(text, uuid, text, uuid, text, text, text, numeric, numeric, numeric, text, date, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.process_purchase_return(text, uuid, text, uuid, text, text, text, numeric, numeric, numeric, text, date, uuid) TO authenticated, service_role;
