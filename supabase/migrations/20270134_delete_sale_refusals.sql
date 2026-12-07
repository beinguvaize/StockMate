-- delete_sale refuses what it cannot undo safely
-- ============================================================================
--
-- Reworked 6 Dec 2026 (was 20270105_b_delete_sale_refusals). Re-derived from
-- production as of 6 Dec: delete_sale is unchanged since 2 Dec (md5 below).
-- The void_sale half of the old migration is DROPPED: production's void_sale
-- (20270113/20270116) already refuses a signed-in caller of another shop and
-- is not executable by anon, with the same guard this PR had. void_sale is not
-- touched here.
--
-- Before (production, read 6 Dec 2026):
--
--   delete_sale(p_id, p_tenant_id, p_user_id) voids the bill through
--   void_sale, sets deleted_at on every invoice of the bill, then on the bill.
--   It checks the tenant and nothing else:
--
--   * A bill with a return: the return already put its goods back; void
--     puts the whole bill back on top (counted twice).
--   * A bill with a GST tax invoice (convert_sale_to_invoice: a number from
--     the shop's INV series, a client GSTIN) or an e-invoice IRN: the invoice
--     is silently soft-deleted, leaving a hole in the series and an IRN on
--     the portal for an invoice the shop no longer has.
--   * Anyone signed in to the shop can delete any bill (the Sales page had
--     no permission check either).
--   * A second call for a deleted bill moves deleted_at again.
--
-- After: same signature (p_id, p_tenant_id, p_user_id), same answer (void).
--   1. tenant guard (as before);
--   2. permission, for a signed-in caller: caller_may('sales','edit') -- the
--      Sales page's own rule. Calls with no request (jobs, the SQL editor,
--      service_role) are not refused, as void_sale does it;
--   3. the bill (row locked); not found: as before;
--   4. already deleted: return, nothing written (a resend after a committed
--      delete is a no-op);
--   5. refuse a bill with a live return             HINT BILL_HAS_RETURN
--   6. refuse a bill with a GST tax invoice          HINT BILL_IS_GST_INVOICE
--   7. refuse a bill whose invoice has an IRN or one HINT BILL_HAS_IRN
--      being generated
--   8. as before: void_sale, invoices deleted_at, sale deleted_at.
--   Every refusal is a plain sentence (MESSAGE) the screens show as is, plus
--   a stable code in HINT.
--
-- What stays consistent with today's production:
--   * Bill number (sales.bill_no, 20270120): the bill is soft-deleted, so its
--     number stays on the row and in the per-shop unique index: never reused.
--   * The invoice keeps its number (the counter of 20270120 never goes back).
--   * Cash book: the bill's SALE rows are hard-deleted by post_sale_to_ledger
--     when deleted_at is set, as before; 20270122 writes their deletion
--     records (tombstones), so a desktop that follows the cash book drops them.
--   * Receipt money on the bill (20270132): void_sale's update makes the
--     replay give it back to the receipt, which re-spreads.
--   * Stock and cost: void_sale's rule (own location, batches back, items
--     fallback), untouched. No sale is re-costed.
--
-- The GST rule, decided from the real schema:
--   * process_sale and edit_sale write an invoice for every bill of a named
--     client with money outstanding: id 'INV-' || sale id, no client GSTIN,
--     sales.invoice_id left NULL. It is NOT a GST tax invoice for this rule.
--   * A GST tax invoice is one issued for the bill on purpose:
--     convert_sale_to_invoice demands a GSTIN, writes an invoice whose id is
--     NOT 'INV-' || sale id and sets sales.invoice_id. Rule: a live invoice
--     with sale_id = the bill and id <> 'INV-' || bill, or sales.invoice_id
--     set to such an id -- the rule edit_sale uses to refuse an edit.
--   * Separately, ANY live invoice of the bill with irn set, or irn_status
--     SUCCESS / PENDING / PROCESSING, is refused.
--
-- No trigger added. Signature unchanged, no overload; grants restated as
-- production has them (postgres, authenticated, service_role).
--
-- Rollback: re-create delete_sale from production's body (md5
-- 2d411f832e6749592fbe6957d8833148). Bills deleted meanwhile stay deleted.

DO $guard$
DECLARE
  v_md5 text;
BEGIN
  v_md5 := md5(pg_get_functiondef('public.delete_sale(text,uuid,uuid)'::regprocedure));
  IF v_md5 <> '2d411f832e6749592fbe6957d8833148' THEN
    RAISE EXCEPTION 'delete_sale is not the body this migration was written against (md5 %). Aborting.', v_md5;
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'delete_sale' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'delete_sale has more than one signature: resolve that first';
  END IF;
  IF to_regprocedure('public.caller_may(text,text)') IS NULL THEN
    RAISE EXCEPTION 'caller_may is missing: apply 20270133_caller_may first.';
  END IF;
END
$guard$;

CREATE OR REPLACE FUNCTION public.delete_sale(p_id text, p_tenant_id uuid, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- delete_sale_refusals (20270134)
DECLARE
  v_sale record;
  v_inv  record;
BEGIN
  IF NOT (is_global_admin() OR p_tenant_id = current_tenant_id()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF COALESCE(auth.role(), '') IN ('anon', 'authenticated')
     AND NOT public.caller_may('sales', 'edit') THEN
    RAISE EXCEPTION USING
      MESSAGE = 'You do not have permission to delete bills. Ask the shop owner to give you Sales edit rights.',
      HINT    = 'BILL_DELETE_NOT_ALLOWED';
  END IF;

  SELECT id, tenant_id, deleted_at, invoice_id INTO v_sale
    FROM public.sales WHERE id = p_id AND tenant_id = p_tenant_id
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Sale % not found for tenant %', p_id, p_tenant_id;
  END IF;

  -- A resend after a committed delete: nothing left to do.
  IF v_sale.deleted_at IS NOT NULL THEN
    RETURN;
  END IF;

  -- A return already put its goods back; voiding would put them back again.
  IF EXISTS (SELECT 1 FROM public.sales_returns
              WHERE sale_id = p_id AND tenant_id = p_tenant_id AND deleted_at IS NULL) THEN
    RAISE EXCEPTION USING
      MESSAGE = 'This bill has a return. Undo the return first (Sales, Returns), then the bill can be deleted.',
      HINT    = 'BILL_HAS_RETURN';
  END IF;

  -- A GST tax invoice issued for this bill (convert_sale_to_invoice): the same
  -- rule edit_sale uses. The automatic invoice 'INV-' || bill is not one.
  SELECT id, invoice_number INTO v_inv
    FROM public.invoices
   WHERE tenant_id = p_tenant_id AND deleted_at IS NULL
     AND (sale_id = p_id OR id = v_sale.invoice_id)
     AND id <> 'INV-' || p_id
   ORDER BY created_at NULLS LAST
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION USING
      MESSAGE = format('This bill has GST invoice %s. Its number has to stay in your series, so the bill cannot be deleted. Fixing it needs a credit note.',
                       COALESCE(v_inv.invoice_number, v_inv.id)),
      HINT    = 'BILL_IS_GST_INVOICE';
  END IF;

  -- An e-invoice number (IRN), or one being generated, on any invoice of it.
  SELECT id, invoice_number INTO v_inv
    FROM public.invoices
   WHERE tenant_id = p_tenant_id AND deleted_at IS NULL AND sale_id = p_id
     AND (irn IS NOT NULL OR upper(COALESCE(irn_status, '')) IN ('SUCCESS', 'PENDING', 'PROCESSING'))
   LIMIT 1;
  IF FOUND THEN
    RAISE EXCEPTION USING
      MESSAGE = format('Invoice %s has an e-invoice number (IRN), or one is being generated, so the bill cannot be deleted here. An IRN is cancelled on the GST portal within 24 hours.',
                       COALESCE(v_inv.invoice_number, v_inv.id)),
      HINT    = 'BILL_HAS_IRN';
  END IF;

  -- Full stock + outstanding reversal (idempotent: void_sale returns early if
  -- already voided).
  PERFORM public.void_sale(p_id, 'Deleted from list', p_user_id);

  -- The bill's automatic invoice goes with it, so it stops showing as a bill
  -- the client owes. Soft delete: its number is kept, never reused.
  UPDATE public.invoices
     SET deleted_at = NOW()
   WHERE sale_id = p_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;

  -- Hide the sale itself. Soft delete: its bill number is kept, never reused.
  UPDATE public.sales SET deleted_at = NOW() WHERE id = p_id AND tenant_id = p_tenant_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.delete_sale(text, uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_sale(text, uuid, uuid) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';
