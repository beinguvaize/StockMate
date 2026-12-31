-- ==============================================================
-- confirm_upi_sale (20270226): a UPI bill confirmed paid after it was saved
-- ==============================================================
-- The phone saves a UPI bill as unpaid while the QR is on screen and, once
-- the cashier says the money came, marks it paid. When the bill had already
-- reached the server it did that with a direct UPDATE of sales.paidAmount,
-- which post_sale_to_ledger reads as a later walk-in collection: the cash
-- book showed 'Collection on sale' for what is the bill's own UPI money.
--
-- This function marks the bill paid the way edit_sale changes paid money
-- (20270225): with app.sale_edit on, the trigger reposts the bill's own
-- money on the bill's date and method, once ('POS sale (edited)', UPI).
--
--   * caller: a member of the bill's shop who may sell (_till_user_can_sell:
--     owner, staff, sales, or a custom login allowed to edit sales); platform
--     admin. The bill must belong to the caller's shop.
--   * only a live UPI bill: a voided or deleted bill is refused, and so is a
--     bill of another method (nothing to confirm).
--   * idempotent: a bill already paid in full is returned as it is and
--     nothing is written (a resend from the phone's queue, or a second tap).
--   * old phone builds keep their direct UPDATE: nothing here changes the
--     table, its triggers or its policies, so they work as before.
--
-- Refuses to apply without 20270225 (see the guard below).
-- New function only. Undo: supabase/tests/confirm_upi_sale_undo.sql (DROP).
-- ==============================================================

-- guard:begin
-- Needs 20270225 (sale_edit_is_not_a_collection): without the app.sale_edit
-- mark in post_sale_to_ledger this function would apply cleanly and every
-- confirm would book 'Collection on sale' again. Refuse instead.
DO $guard$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc
                  WHERE oid = 'public.post_sale_to_ledger()'::regprocedure
                    AND prosrc LIKE '%app.sale_edit%') THEN
    RAISE EXCEPTION 'confirm_upi_sale needs 20270225 (sale_edit_is_not_a_collection) first: post_sale_to_ledger has no app.sale_edit mark. Nothing was applied.'
      USING ERRCODE = 'P0001';
  END IF;
END
$guard$;
-- guard:end

CREATE FUNCTION public.confirm_upi_sale(p_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $fn$
DECLARE
  v_sale   public.sales%ROWTYPE;
  v_tenant uuid := public.current_tenant_id();
  v_admin  boolean := COALESCE(public.is_global_admin(), false);
BEGIN
  IF coalesce(trim(p_id), '') = '' THEN
    RAISE EXCEPTION 'Which bill? No bill id was sent.' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_sale FROM public.sales
   WHERE id = p_id AND (v_admin OR tenant_id = v_tenant)
   FOR UPDATE;
  IF NOT FOUND THEN
    -- Another shop's bill reads the same as no bill.
    RAISE EXCEPTION 'Bill % not found.', p_id USING ERRCODE = 'P0002';
  END IF;
  IF NOT v_admin AND NOT public._till_user_can_sell(v_sale.tenant_id, (auth.uid())::text) THEN
    RAISE EXCEPTION 'Access denied: this login cannot take payments.' USING ERRCODE = '42501';
  END IF;
  IF v_sale.deleted_at IS NOT NULL OR v_sale.voided_at IS NOT NULL THEN
    RAISE EXCEPTION 'This bill was cancelled, so its UPI payment cannot be confirmed.' USING ERRCODE = '22023';
  END IF;
  IF upper(coalesce(v_sale."paymentMethod", '')) <> 'UPI' THEN
    RAISE EXCEPTION 'This bill is not a UPI bill (%).', coalesce(v_sale."paymentMethod", 'no method') USING ERRCODE = '22023';
  END IF;

  -- Already paid in full: a resend or a second tap. Nothing is written.
  IF round(coalesce(v_sale."paidAmount", 0)::numeric, 2) >= round(coalesce(v_sale."totalAmount", 0)::numeric, 2)
     AND upper(coalesce(v_sale."paymentStatus", '')) = 'PAID' THEN
    RETURN jsonb_build_object('id', v_sale.id, 'confirmed', true, 'changed', false);
  END IF;

  -- The bill's own money, not a collection: post_sale_to_ledger reposts it
  -- on the bill's date and method while this mark is on (20270225).
  PERFORM set_config('app.sale_edit', 'on', true);
  UPDATE public.sales
     SET "paymentStatus" = 'PAID',
         "paidAmount"    = greatest(coalesce("paidAmount", 0), coalesce("totalAmount", 0))
   WHERE id = v_sale.id;
  PERFORM set_config('app.sale_edit', '', true);

  RETURN jsonb_build_object('id', v_sale.id, 'confirmed', true, 'changed', true);
END
$fn$;

REVOKE ALL ON FUNCTION public.confirm_upi_sale(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.confirm_upi_sale(text) TO authenticated, service_role;

COMMENT ON FUNCTION public.confirm_upi_sale(text) IS
  'Marks a live UPI bill paid in full as the bill''s own money (not a collection). Idempotent. 20270226.';
