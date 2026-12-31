-- Undo of 20270313: the one-parameter function of 20270226 with the locks of
-- 20270237 again, word for word.
-- A phone that sends p_amount is then told the function is not there; what it
-- confirmed waits in its sync list. Take the phone build back first.
BEGIN;
SET LOCAL lock_timeout = '10s';
DROP FUNCTION public.confirm_upi_sale(text, numeric);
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

  -- client_lock_order (20270237): the bill's client first, then the bill row,
  -- the order edit_sale and the replay use (no lock inversion).
  IF NOT public._lock_sale_client(p_id, CASE WHEN v_admin THEN NULL ELSE v_tenant END) THEN NULL; END IF;
  SELECT * INTO v_sale FROM public.sales
   WHERE id = p_id AND (v_admin OR tenant_id = v_tenant)
   FOR UPDATE;
  -- 20270237: the client the locked row names (held already: no wait). An
  -- IF, not PERFORM: FOUND still says whether the bill was found.
  IF NOT public._lock_sale_client(p_id, CASE WHEN v_admin THEN NULL ELSE v_tenant END) THEN NULL; END IF;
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
COMMIT;
