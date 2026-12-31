-- ============================================================================
-- Cash return and refund, follow-up: a bill with a refunded return cannot be
-- voided, deleted, moved to another client or re-totalled by a direct write
-- ============================================================================
--
-- What was checked (DEV, rolled back): a paid bill of 1180, returned in full,
-- 1180 paid back in cash. Client balance 0.
--   * edit_sale            refused already: "Cannot edit a sale that has
--                          returns. Reverse the return first." and the
--                          reverse is refused while the refund lives
--                          (20270189). Nothing to add to edit_sale.
--   * void_sale            refused (20270189).
--   * delete_sale          refused already (a bill with a return).
--   * a direct UPDATE / DELETE on public.sales (RLS tenant_update lets any
--     login of the shop write the row through REST):
--       voided_at set      -> balance 0 -> 1180, refund journal left alone
--       DELETE (soft)      -> balance 0 -> 1180
--     The client is shown owing 1180 although the money went back to them.
--
-- Rule: while a live refund points at a return of the bill, the bill's
-- voided_at and deleted_at cannot be set, and its client ("shopId") and total
-- ("totalAmount") cannot change. HINT RETURN_HAS_REFUND, as void_sale and
-- reverse_sales_return. Delete the refund first (owner), then change the bill.
-- The RPCs above refuse earlier with their own words; this only closes the
-- direct-write door and any future function that forgets the check.
--
-- Not covered on purpose: "paidAmount". _fifo_replay_client_payments rewrites
-- it on a client's bills whenever a receipt moves, so a guard there would
-- break client payments. A direct write lowering what was paid is the same
-- hole on every bill, refund or not (RLS lets any member write any column);
-- that is a separate task, not this feature.
--
-- Restore: stands aside while app.restoring is on, as every shop trigger.
-- Undo: supabase/tests/client_refunds_undo.sql drops the trigger and function.
-- ============================================================================

CREATE OR REPLACE FUNCTION public._trg_sales_refund_guard()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $fn$
BEGIN
  -- A restore puts back exactly what was saved.
  IF public.is_restoring() THEN RETURN NEW; END IF;

  IF EXISTS (SELECT 1
               FROM public.client_refunds f
               JOIN public.sales_returns r ON r.id = f.return_id AND r.tenant_id = f.tenant_id
              WHERE r.sale_id = OLD.id
                AND f.tenant_id = OLD.tenant_id
                AND f.deleted_at IS NULL) THEN
    RAISE EXCEPTION USING
      MESSAGE = 'Money was paid back on a return of this bill. Delete that refund first, then edit the bill.',
      HINT = 'RETURN_HAS_REFUND';
  END IF;
  RETURN NEW;
END;
$fn$;

REVOKE ALL ON FUNCTION public._trg_sales_refund_guard() FROM PUBLIC, anon, authenticated, service_role;

DROP TRIGGER IF EXISTS trg_sales_refund_guard ON public.sales;
CREATE TRIGGER trg_sales_refund_guard
  BEFORE UPDATE ON public.sales
  FOR EACH ROW
  WHEN (   (OLD.voided_at  IS NULL AND NEW.voided_at  IS NOT NULL)
        OR (OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL)
        OR OLD."shopId"      IS DISTINCT FROM NEW."shopId"
        OR OLD."totalAmount" IS DISTINCT FROM NEW."totalAmount")
  EXECUTE FUNCTION public._trg_sales_refund_guard();

-- ── closing checks ─────────────────────────────────────────────────────────
DO $chk$
BEGIN
  IF (SELECT count(*) FROM pg_trigger WHERE tgrelid = 'public.sales'::regclass AND tgname = 'trg_sales_refund_guard') <> 1 THEN
    RAISE EXCEPTION 'trg_sales_refund_guard missing';
  END IF;
  IF has_function_privilege('anon', 'public._trg_sales_refund_guard()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._trg_sales_refund_guard()', 'EXECUTE') THEN
    RAISE EXCEPTION '_trg_sales_refund_guard must not be callable by clients';
  END IF;
  IF position('is_restoring()' in (SELECT prosrc FROM pg_proc WHERE proname = '_trg_sales_refund_guard' AND pronamespace = 'public'::regnamespace)) = 0 THEN
    RAISE EXCEPTION '_trg_sales_refund_guard must stand aside during a restore';
  END IF;
END $chk$;
