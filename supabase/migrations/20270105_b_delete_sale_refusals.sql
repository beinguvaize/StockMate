-- delete_sale refuses what it cannot undo safely
-- ============================================================================
--
-- Before (production catalog, read 2 Dec 2026; DEV identical bar comments):
--
--   delete_sale(p_id, p_tenant_id, p_user_id) voided the bill through
--   void_sale (stock back to the first warehouse, batches restored), set
--   deleted_at on every invoice of the bill, then on the bill. It checked the
--   tenant and nothing else:
--
--   * A bill with a return: the return had already put its goods back; void
--     put the whole bill back on top (counted twice).
--   * A bill with a GST tax invoice (convert_sale_to_invoice: a number from
--     the shop's INV series, a client GSTIN) or an e-invoice IRN: the invoice
--     was silently soft-deleted, leaving a hole in the series and an IRN on
--     the portal for an invoice the shop no longer has.
--   * Anyone signed in to the shop could delete any bill (the Sales page had
--     no permission check either).
--   * A second call for a deleted bill moved deleted_at again.
--
--   void_sale(p_id, ...) is executable by anon and authenticated (the phone
--   calls it) and looked the bill up by id alone: any signed-in user of any
--   shop could void another shop's bill.
--
-- After:
--
--   delete_sale, same signature, same answer (void). In this order:
--     1. tenant guard (as before);
--     2. permission: caller_may('sales','edit') -- the Sales page's own rule;
--     3. the bill (row locked); not found: as before;
--     4. already deleted: return, nothing written (a retry after a committed
--        delete is a no-op);
--     5. refuse a bill with a live return             HINT BILL_HAS_RETURN
--     6. refuse a bill with a GST tax invoice          HINT BILL_IS_GST_INVOICE
--     7. refuse a bill whose invoice has an IRN or one HINT BILL_HAS_IRN
--        being generated
--     8. as before: void_sale, invoices deleted_at, sale deleted_at.
--   Every refusal is a plain sentence (MESSAGE) the screens show as is, plus
--   a stable code in HINT for the screens that want to pick wording.
--
-- The GST rule, decided from the real schema:
--   * process_sale and edit_sale write an invoice for every bill of a named
--     client with money outstanding: id 'INV-' || sale id, no client GSTIN,
--     sales.invoice_id left NULL. tg_invoices_issue_number gives it a number
--     from the INV series too, so "has an invoice number" would block every
--     ordinary credit bill. It is NOT a GST tax invoice for this rule.
--   * A GST tax invoice is one issued for the bill on purpose:
--     convert_sale_to_invoice ("Issue GST invoice") demands a GSTIN, writes an
--     invoice whose id is NOT 'INV-' || sale id and sets sales.invoice_id.
--     Rule: a live invoice with sale_id = the bill and id <> 'INV-' || bill,
--     or sales.invoice_id set to such an id. This is exactly the rule
--     edit_sale already uses to refuse an edit, so Edit and Delete agree.
--   * Separately, ANY live invoice of the bill (the automatic one included:
--     tg_auto_enqueue_irn queues every new invoice when auto IRN is on) with
--     irn set, or irn_status SUCCESS / PENDING / PROCESSING, is refused.
--     FAILED, NOT_APPLICABLE or none: allowed.
--
-- void_sale: the same body with one guard added before any write: a signed-in
-- caller (anon / authenticated) may void only a bill of their own shop
-- (global admin excepted). auth.role() is NULL for the postgres owner and for
-- calls with no request, so jobs and the SQL editor are unaffected; inside
-- delete_sale auth.uid() is preserved, so the guard is transparent there.
-- anon loses EXECUTE on both (no anon caller exists).
--
-- Not changed: void_sale's stock rule (back to the first warehouse by
-- created_at, not the bill's own store) -- reported, not fixed here.
-- No trigger added; no restore guard needed (functions called by people).
-- Signatures unchanged, no overload. provolatile kept (VOLATILE).
--
-- Rollback: re-create both functions from the bodies read on 2 Dec 2026
-- (pg_get_functiondef on PROD, md5 2d411f83.. / 2e3b2a2e..) and restore
-- EXECUTE to anon. Bills deleted meanwhile stay deleted.

DO $guard$
DECLARE
  r record;
  v_def text;
BEGIN
  FOR r IN
    SELECT * FROM (VALUES
      ('public.delete_sale(text,uuid,uuid)', ARRAY['2d411f832e6749592fbe6957d8833148','de9d99ed38ac28f5d3e3e2672631d050']),
      ('public.void_sale(text,text,uuid)',   ARRAY['2e3b2a2ee717e0f33d3db62120848fbe','ac752ca07d154584b88975c79bc5d4cf'])
    ) AS v(sig, md5s)
  LOOP
    v_def := pg_get_functiondef(r.sig::regprocedure);
    IF NOT (md5(v_def) = ANY (r.md5s))
       AND position('delete_sale_refusals' IN v_def) = 0 THEN
      RAISE EXCEPTION '% is not the body this migration was written against (md5 %). Aborting.',
        r.sig, md5(v_def);
    END IF;
  END LOOP;
  IF to_regprocedure('public.caller_may(text,text)') IS NULL THEN
    RAISE EXCEPTION 'caller_may is missing: apply 20270105_a_caller_may first.';
  END IF;
END
$guard$;

CREATE OR REPLACE FUNCTION public.delete_sale(p_id text, p_tenant_id uuid, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- delete_sale_refusals (20270105_b)
DECLARE
  v_sale record;
  v_inv  record;
BEGIN
  IF NOT (is_global_admin() OR p_tenant_id = current_tenant_id()) THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF NOT public.caller_may('sales', 'edit') THEN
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

  -- A retry after a committed delete: nothing left to do.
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
  -- the client owes.
  UPDATE public.invoices
     SET deleted_at = NOW()
   WHERE sale_id = p_id AND tenant_id = p_tenant_id AND deleted_at IS NULL;

  -- Hide the sale itself.
  UPDATE public.sales SET deleted_at = NOW() WHERE id = p_id AND tenant_id = p_tenant_id;
END;
$function$;

CREATE OR REPLACE FUNCTION public.void_sale(p_id text, p_reason text DEFAULT NULL::text, p_user_id uuid DEFAULT NULL::uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- delete_sale_refusals (20270105_b): tenant guard added; otherwise unchanged.
DECLARE v_sale RECORD; v_consumption RECORD; item RECORD; v_location UUID;
BEGIN
  SELECT * INTO v_sale FROM public.sales WHERE id = p_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found', p_id; END IF;

  -- A signed-in caller voids only their own shop's bills.
  IF COALESCE(auth.role(), '') IN ('anon', 'authenticated')
     AND v_sale.tenant_id IS DISTINCT FROM public.current_tenant_id()
     AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

  IF v_sale.voided_at IS NOT NULL THEN RETURN; END IF;

  SELECT id INTO v_location FROM public.inventory_locations
   WHERE tenant_id = v_sale.tenant_id AND type = 'WAREHOUSE'
   ORDER BY created_at ASC NULLS LAST LIMIT 1;

  FOR v_consumption IN SELECT * FROM public.sale_batch_consumption WHERE sale_id = p_id LOOP
    UPDATE public.product_batches
       SET qty_remaining = qty_remaining + v_consumption.qty_taken, updated_at = NOW()
     WHERE id = v_consumption.batch_id;
  END LOOP;
  DELETE FROM public.sale_batch_consumption WHERE sale_id = p_id;

  -- Phase 5a: lines from sale_items, not the blob. product_name is the
  -- snapshot taken when the bill was issued, so the movement log records the
  -- name the customer saw even if the product has since been renamed.
  FOR item IN
    SELECT si.product_id AS pid, COALESCE(si.quantity, 0) AS qty, si.product_name AS name
      FROM public.sale_items si
     WHERE si.sale_id = p_id AND si.deleted_at IS NULL
     ORDER BY si.line_no
  LOOP
    -- A line whose product no longer exists carries product_id NULL. It skips
    -- the inventory write -- there is no balance to adjust -- but still
    -- records the movement, which is the audit trail that matters.
    IF v_location IS NOT NULL AND item.pid IS NOT NULL THEN
      UPDATE public.inventory_balances SET quantity = quantity + item.qty, updated_at = NOW()
       WHERE location_id = v_location AND product_id = item.pid AND tenant_id = v_sale.tenant_id;
    END IF;
    INSERT INTO public.movement_log (id, date, product_id, product_name, type, quantity, reason, user_id, tenant_id)
    VALUES (gen_random_uuid()::text, to_char(NOW(), 'YYYY-MM-DD'), item.pid, item.name, 'IN', item.qty,
            'Void sale: ' || p_id || COALESCE(' (' || p_reason || ')', ''),
            COALESCE(p_user_id::text, v_sale."bookedBy"), v_sale.tenant_id);
  END LOOP;

  IF UPPER(COALESCE(v_sale."paymentMethod",'')) = 'CREDIT' AND v_sale."shopId" IS NOT NULL THEN
    UPDATE public.clients
       SET outstanding_balance = GREATEST(0, COALESCE(outstanding_balance,0) - COALESCE(v_sale."totalAmount",0))
     WHERE id = v_sale."shopId" AND tenant_id = v_sale.tenant_id;
  END IF;

  UPDATE public.appointments
     SET sale_id = NULL, status = 'BOOKED'
   WHERE sale_id = p_id AND tenant_id = v_sale.tenant_id;

  UPDATE public.sales
     SET voided_at = NOW(),
         void_reason = p_reason,
         "paymentStatus" = 'VOIDED',
         status = 'VOIDED'
   WHERE id = p_id;
END;
$function$;

REVOKE ALL ON FUNCTION public.delete_sale(text, uuid, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.delete_sale(text, uuid, uuid) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.void_sale(text, text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.void_sale(text, text, uuid) TO authenticated, service_role;
