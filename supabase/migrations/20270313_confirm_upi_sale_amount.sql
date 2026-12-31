-- ==============================================================
-- 20270313  confirm_upi_sale takes the amount that arrived
-- ==============================================================
-- Goes in AFTER 20270237 and 20270259: 20270237 rewrites confirm_upi_sale(text)
-- by name, and this one replaces that function. Refused without 20270237.
--
-- Before (20270226, 20270237): the bill id only, and always the whole bill.
--   * A part payment could not be confirmed: it became paid in full.
--   * Receipts already on the bill were counted as this payment. An advance of
--     100 lands on the waiting bill of 114.75 by itself; the confirm then put
--     only 14.75 in the cash book and the advance was gone.
--   * A driver, or a login with its own list of rights, may save a bill but
--     could be refused here.
--
-- After: confirm_upi_sale(p_id, p_amount). p_amount is what arrived by UPI
-- now; left out, the whole bill.
--   * It is the bill's OWN money. A general advance on the bill makes room for
--     it and goes back to the client (the replay of 20270132 spreads it again):
--     the advance above stays 100 and the cash book has 114.75.
--   * Money collected for this bill stays, and the amount is added to it, never
--     more than the bill: 'Collection on sale' rows less their reversals, and
--     receipts that name the bill (Record payment, or ticked on Collect payment).
--   * Paid less than the bill: PARTIAL, and the rest stays due.
--   * Once per bill: a resend is known by the bill (processed_ops) and writes
--     nothing, whatever happened to the bill since. One exception: the bill
--     holds money that the cash book does not have. Then the row is posted.
--   * Who may: whoever may edit sales (caller_may, the rule the apps draw by),
--     in the bill's shop. Asked first, so that a phone asking with no bill id
--     learns whether this login may.
--
-- The one-parameter function is dropped: with both, a call with only p_id
-- would be "not unique". A caller that sends only p_id gets the new one.
--
-- One DO block: all of it or nothing. No table, trigger or policy changes.
-- Undo: supabase/tests/confirm_upi_sale_amount_undo.sql (20270237's body again).
-- ==============================================================
DO $mig$
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF to_regprocedure('public.confirm_upi_sale(text)') IS NULL THEN
    RAISE EXCEPTION '20270313 needs 20270226 (confirm_upi_sale) first, or it is applied already. Nothing was applied.';
  END IF;
  IF to_regprocedure('public._lock_sale_client(text, uuid)') IS NULL
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.confirm_upi_sale(text)'::regprocedure) <> '91b279bf1565f52a2e6a37955ba40899' THEN
    RAISE EXCEPTION '20270313 needs 20270237 (client_lock_order) first: confirm_upi_sale is not the body it leaves. Nothing was applied.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE oid = 'public.post_sale_to_ledger()'::regprocedure
                  AND prosrc LIKE '%app.sale_edit%' AND prosrc LIKE '%receipt_paid%') THEN
    RAISE EXCEPTION '20270313 needs 20270225 (sale_edit_is_not_a_collection): post_sale_to_ledger has no app.sale_edit mark. Nothing was applied.';
  END IF;

  DROP FUNCTION public.confirm_upi_sale(text);

  EXECUTE $ddl$
CREATE FUNCTION public.confirm_upi_sale(p_id text, p_amount numeric DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $fn$
-- confirm_upi_sale_amount (20270313)
DECLARE
  v_sale     public.sales%ROWTYPE;
  v_tenant   uuid := public.current_tenant_id();
  v_admin    boolean := COALESCE(public.is_global_admin(), false);
  v_total    numeric;
  v_receipts numeric;
  v_later    numeric;   -- collected on the bill after it was made, less what was reversed
  v_named    numeric;   -- receipts of the client that name this bill
  v_cash     numeric;   -- what the cash book holds for the bill
  v_own      numeric;
  v_paid     numeric;
BEGIN
  IF NOT v_admin AND NOT public.caller_may('sales', 'edit') THEN
    RAISE EXCEPTION 'This login may not record payments on bills. Ask the owner.' USING ERRCODE = '42501';
  END IF;
  IF COALESCE(trim(p_id), '') = '' THEN
    RAISE EXCEPTION 'Which bill? No bill id was sent.' USING ERRCODE = '22023';
  END IF;
  IF p_amount IS NOT NULL AND NOT (round(p_amount, 2) > 0 AND p_amount < 'Infinity') THEN
    RAISE EXCEPTION 'The amount that arrived must be more than 0.' USING ERRCODE = '22023';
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

  v_total    := round(COALESCE(v_sale."totalAmount", 0)::numeric, 2);
  v_receipts := COALESCE(v_sale.receipt_paid, 0);
  v_own      := COALESCE(v_sale."paidAmount", 0) - v_receipts;
  SELECT COALESCE(sum(CASE WHEN note = 'Collection reversed' THEN -amount ELSE amount END)
                    FILTER (WHERE note IN ('Collection on sale', 'Collection reversed')), 0),
         COALESCE(sum(CASE WHEN upper(direction) = 'OUT' THEN -amount ELSE amount END), 0)
    INTO v_later, v_cash
    FROM public.account_transactions
   WHERE ref_type = 'SALE' AND ref_id = p_id AND tenant_id = v_sale.tenant_id;

  -- First, so that a resend is no error when the bill was cancelled since. A
  -- refusal below takes this row back with it.
  INSERT INTO public.processed_ops (fn, op_id, tenant_id)
  VALUES ('confirm_upi_sale', p_id, v_sale.tenant_id)
  ON CONFLICT DO NOTHING;
  IF NOT FOUND THEN
    IF v_sale.deleted_at IS NOT NULL OR v_sale.voided_at IS NOT NULL
       OR upper(COALESCE(v_sale."paymentMethod", '')) <> 'UPI'
       OR round(v_own, 2) <= round(v_cash, 2) THEN
      RETURN jsonb_build_object('id', v_sale.id, 'confirmed', true, 'changed', false);
    END IF;
    -- The bill holds money the cash book does not have. The sales trigger posts
    -- a change of the money, so it is taken off and put back; the replay stands
    -- aside, and the bill ends as it was.
    PERFORM set_config('app.sale_edit', 'on', true), set_config('app.fifo_replay', 'on', true);
    UPDATE public.sales SET "paidAmount" = v_receipts + greatest(v_later, 0) WHERE id = p_id AND tenant_id = v_sale.tenant_id;
    UPDATE public.sales SET "paidAmount" = v_sale."paidAmount" WHERE id = p_id AND tenant_id = v_sale.tenant_id;
    PERFORM set_config('app.sale_edit', '', true), set_config('app.fifo_replay', '', true);
    RETURN jsonb_build_object('id', v_sale.id, 'confirmed', true, 'changed', true);
  END IF;
  IF v_sale.deleted_at IS NOT NULL OR v_sale.voided_at IS NOT NULL THEN
    RAISE EXCEPTION 'This bill was cancelled, so its UPI payment cannot be confirmed.' USING ERRCODE = '22023';
  END IF;
  IF upper(COALESCE(v_sale."paymentMethod", '')) <> 'UPI' THEN
    RAISE EXCEPTION 'This bill was changed to % after it was saved, so the UPI payment was not added to it. Open the bill: if the money is missing there, use Record payment; if it is there, tap Discard in the sync list.',
      COALESCE(NULLIF(upper(v_sale."paymentMethod"), ''), 'another method') USING ERRCODE = '22023';
  END IF;

  SELECT COALESCE(sum((e ->> 'amount')::numeric), 0) INTO v_named
    FROM public.client_payments cp, jsonb_array_elements(cp.allocated_to) e
   WHERE cp.tenant_id = v_sale.tenant_id AND cp.client_id = v_sale."shopId" AND cp.deleted_at IS NULL
     AND (cp.for_sale_id = p_id OR p_id = ANY (cp.for_bills)) AND e ->> 'sale_id' = p_id;
  -- Never below what the bill holds of its own already.
  v_own := greatest(v_own, least(v_total - v_named, v_later + COALESCE(round(p_amount, 2), v_total)));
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
$fn$
  $ddl$;

  REVOKE ALL ON FUNCTION public.confirm_upi_sale(text, numeric) FROM PUBLIC, anon;
  GRANT EXECUTE ON FUNCTION public.confirm_upi_sale(text, numeric) TO authenticated, service_role;
  COMMENT ON FUNCTION public.confirm_upi_sale(text, numeric) IS
    'A UPI payment arrived for a waiting bill: books p_amount (default the whole bill) once, as the bill''s own money. 20270313.';
  NOTIFY pgrst, 'reload schema';
END
$mig$;
