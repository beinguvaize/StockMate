-- ==============================================================
-- 20270313  confirm_upi_sale takes the amount that arrived
-- ==============================================================
-- Before (20270226): the bill id only, and always the whole bill. Two faults.
--   * A part payment could not be confirmed: it became paid in full.
--   * Receipts already on the bill were counted as this payment. An advance of
--     100 lands on the waiting bill of 114.75 by itself; the confirm then put
--     only 14.75 in the cash book and the advance was gone.
--
-- After: confirm_upi_sale(p_id, p_amount). p_amount is what arrived by UPI
-- now; left out, the whole bill.
--   * It is the bill's OWN money. Receipts on the bill make room for it and go
--     back to the client (the replay of 20270132 spreads them again): the
--     advance above stays 100 and the cash book has 114.75.
--   * Money collected on the bill after it was made ('Collection on sale'
--     rows) stays, and the amount is added to it. Never more than the bill.
--   * Paid less than the bill: PARTIAL, and the rest stays due.
--   * Once per bill: a resend is known by the bill (processed_ops) and writes
--     nothing, whatever happened to the bill since.
--
-- The one-parameter function is dropped: with both, a call with only p_id
-- would be "not unique". A caller that sends only p_id gets the new one.
--
-- Who may call it, and what is refused, is as in 20270226. No table, trigger or
-- policy changes. Undo: supabase/tests/confirm_upi_sale_amount_undo.sql.
-- ==============================================================
SET lock_timeout = '10s';

DO $guard$
BEGIN
  IF to_regprocedure('public.confirm_upi_sale(text)') IS NULL THEN
    RAISE EXCEPTION '20270313 needs 20270226 (confirm_upi_sale) first, or it is applied already. Nothing was applied.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.post_sale_to_ledger()'::regprocedure
                  AND prosrc LIKE '%app.sale_edit%' AND prosrc LIKE '%receipt_paid%') THEN
    RAISE EXCEPTION '20270313 needs 20270225 (sale_edit_is_not_a_collection): post_sale_to_ledger has no app.sale_edit mark. Nothing was applied.';
  END IF;
END
$guard$;

DROP FUNCTION public.confirm_upi_sale(text);

CREATE FUNCTION public.confirm_upi_sale(p_id text, p_amount numeric DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $fn$
-- confirm_upi_sale_amount (20270313)
DECLARE
  v_sale     public.sales%ROWTYPE;
  v_admin    boolean := COALESCE(public.is_global_admin(), false);
  v_total    numeric;
  v_receipts numeric;
  v_later    numeric;   -- collected on the bill after it was made
  v_own      numeric;
  v_paid     numeric;
BEGIN
  IF COALESCE(trim(p_id), '') = '' THEN
    RAISE EXCEPTION 'Which bill? No bill id was sent.' USING ERRCODE = '22023';
  END IF;
  IF p_amount IS NOT NULL AND NOT (round(p_amount, 2) > 0 AND p_amount < 'Infinity') THEN
    RAISE EXCEPTION 'The amount that arrived must be more than 0.' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_sale FROM public.sales
   WHERE id = p_id AND (v_admin OR tenant_id = public.current_tenant_id())
   FOR UPDATE;
  IF NOT FOUND THEN
    -- Another shop's bill reads the same as no bill.
    RAISE EXCEPTION 'Bill % not found.', p_id USING ERRCODE = 'P0002';
  END IF;
  IF NOT v_admin AND NOT public._till_user_can_sell(v_sale.tenant_id, (auth.uid())::text) THEN
    RAISE EXCEPTION 'Access denied: this login cannot take payments.' USING ERRCODE = '42501';
  END IF;
  -- First, so that a resend is no error when the bill was cancelled since. A
  -- refusal below takes this row back with it.
  INSERT INTO public.processed_ops (fn, op_id, tenant_id)
  VALUES ('confirm_upi_sale', p_id, v_sale.tenant_id)
  ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('id', v_sale.id, 'confirmed', true, 'changed', false);
  END IF;
  IF v_sale.deleted_at IS NOT NULL OR v_sale.voided_at IS NOT NULL THEN
    RAISE EXCEPTION 'This bill was cancelled, so its UPI payment cannot be confirmed.' USING ERRCODE = '22023';
  END IF;
  IF upper(COALESCE(v_sale."paymentMethod", '')) <> 'UPI' THEN
    RAISE EXCEPTION 'This bill is not a UPI bill (%).', COALESCE(v_sale."paymentMethod", 'no method') USING ERRCODE = '22023';
  END IF;

  v_total    := round(COALESCE(v_sale."totalAmount", 0)::numeric, 2);
  v_receipts := COALESCE(v_sale.receipt_paid, 0);
  SELECT COALESCE(sum(amount), 0) INTO v_later
    FROM public.account_transactions
   WHERE ref_type = 'SALE' AND ref_id = p_id AND tenant_id = v_sale.tenant_id
     AND note = 'Collection on sale';
  -- Never below what the bill holds of its own already.
  v_own := greatest(COALESCE(v_sale."paidAmount", 0) - v_receipts,
                    least(v_total, v_later + COALESCE(round(p_amount, 2), v_total)));
  -- Receipts keep only the room that is left; the sales trigger spreads them
  -- again over the client's bills.
  v_receipts := least(v_receipts, greatest(0, v_total - v_own));
  v_paid     := v_own + v_receipts;

  -- The bill's own money, not a collection: post_sale_to_ledger posts it on
  -- the bill's date and method while this mark is on (20270225).
  PERFORM set_config('app.sale_edit', 'on', true);
  UPDATE public.sales
     SET "paidAmount"    = v_paid,
         receipt_paid    = v_receipts,
         "paymentStatus" = CASE WHEN v_paid >= v_total THEN 'PAID' ELSE 'PARTIAL' END
   WHERE id = p_id AND tenant_id = v_sale.tenant_id;
  PERFORM set_config('app.sale_edit', '', true);

  -- The invoice follows a change of the bill's figures. Where an advance had
  -- paid the whole bill they do not change, and its invoice still says unpaid.
  UPDATE public.invoices i
     SET paid_amount = s."paidAmount", payment_status = s."paymentStatus"
    FROM public.sales s
   WHERE s.id = p_id AND s.tenant_id = v_sale.tenant_id AND i.tenant_id = s.tenant_id
     AND (i.id = 'INV-' || s.id OR i.sale_id = s.id) AND i.deleted_at IS NULL
     AND (i.paid_amount IS DISTINCT FROM s."paidAmount" OR i.payment_status IS DISTINCT FROM s."paymentStatus");

  RETURN jsonb_build_object('id', v_sale.id, 'confirmed', true, 'changed', true);
END
$fn$;

REVOKE ALL ON FUNCTION public.confirm_upi_sale(text, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.confirm_upi_sale(text, numeric) TO authenticated, service_role;

COMMENT ON FUNCTION public.confirm_upi_sale(text, numeric) IS
  'A UPI payment arrived for a waiting bill: books p_amount (default the whole bill) once, as the bill''s own money. 20270313.';

RESET lock_timeout;
