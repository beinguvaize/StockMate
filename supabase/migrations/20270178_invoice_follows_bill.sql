-- 20270178_invoice_follows_bill
--
-- A bill is a sales row AND an invoices row (the automatic one, id
-- 'INV-' || sale id, written by process_sale / edit_sale). Both carry the
-- paid amount and payment status, and nothing kept them in step: each writer
-- had to remember to write both. These did not:
--
--   * the phone's UPI "payment received" follow-up writes sales."paidAmount"
--     / "paymentStatus" directly (sync updateOnlineOrQueue('sales', ...)), so
--     the invoice stayed UNPAID while the bill said PAID;
--   * unvoid_sale writes the bill's paid amount / PAID, never the invoice;
--   * void_sale marks the bill VOIDED and leaves the invoice live;
--   * settle_sale_payment writes 'INV-' || bill only, not a bill's live GST
--     invoice (the client-payment replay writes both);
--   * any other direct sales update (web updateSale, old builds, SQL).
--
-- After: the bill is the one truth and its invoices follow it, from the
-- database, whoever wrote the bill. One AFTER UPDATE trigger on sales,
-- trg_sales_invoice_follows_bill -> tg_sales_invoice_follows_bill():
--
--   * paid amount / status change on a live (not voided, not deleted) bill:
--     the bill's live invoices ('INV-' || id, and an invoice whose sale_id is
--     the bill -- the same set the replay writes) get paid_amount = the
--     bill's "paidAmount" (2 dp) and payment_status = the bill's
--     "paymentStatus" (PAID / PARTIAL / UNPAID; anything else is worked out
--     from paid vs total). Rows already equal are not written.
--   * the bill is voided: its automatic invoice ('INV-' || id only) gets
--     status = 'CANCELLED'. Kept, not deleted; its paid figures are left as
--     they were (the replay still zeroes a voided credit bill's invoice, as
--     before). A GST invoice of a voided bill is NOT touched: cancelling a
--     tax invoice (and its IRN) is the owner's decision.
--   * the bill is un-voided: a CANCELLED automatic invoice goes back to
--     'DRAFT' (what every automatic invoice is written with) and then follows
--     the bill's paid figures as above.
--   * a deleted bill: nothing (delete_sale soft-deletes its invoices itself).
--
-- Skips while a shop restore runs (public.is_restoring(), app.restoring):
-- the restore puts back exactly what was saved.
--
-- Books do not move: gl_post_sales, _client_balance, get_pl_ranged, the cash
-- book and GSTR read sales / client_payments, never invoices. The trigger
-- writes invoices only; invoices has no trigger that writes anything else
-- (trg_set_updated_at only on UPDATE). No function signature changes; no new
-- column. Existing rows are not repaired.
--
-- ROLLBACK:
--   DROP TRIGGER IF EXISTS trg_sales_invoice_follows_bill ON public.sales;
--   DROP FUNCTION IF EXISTS public.tg_sales_invoice_follows_bill();
-- (Invoices it already wrote keep their values; CANCELLED ones can be found
--  with status = 'CANCELLED' AND id = 'INV-' || sale_id.)

CREATE OR REPLACE FUNCTION public.tg_sales_invoice_follows_bill()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
-- invoice_follows_bill (20270178)
DECLARE
  v_paid   numeric;
  v_total  numeric;
  v_status text;
BEGIN
  -- A restore puts back exactly what was saved; stand aside.
  IF public.is_restoring() THEN
    RETURN NULL;
  END IF;

  -- delete_sale soft-deletes the bill's invoices itself.
  IF NEW.deleted_at IS NOT NULL THEN
    RETURN NULL;
  END IF;

  -- Voided now: the automatic invoice is cancelled, kept, figures untouched.
  IF NEW.voided_at IS NOT NULL THEN
    IF OLD.voided_at IS NULL THEN
      UPDATE public.invoices
         SET status = 'CANCELLED'
       WHERE tenant_id = NEW.tenant_id
         AND id = 'INV-' || NEW.id
         AND deleted_at IS NULL
         AND status IS DISTINCT FROM 'CANCELLED';
    END IF;
    RETURN NULL;
  END IF;

  -- Un-voided: the automatic invoice comes back.
  IF OLD.voided_at IS NOT NULL THEN
    UPDATE public.invoices
       SET status = 'DRAFT'
     WHERE tenant_id = NEW.tenant_id
       AND id = 'INV-' || NEW.id
       AND deleted_at IS NULL
       AND status = 'CANCELLED';
  END IF;

  v_paid  := round(COALESCE(NEW."paidAmount", 0)::numeric, 2);
  v_total := round(COALESCE(NEW."totalAmount", 0)::numeric, 2);
  v_status := upper(COALESCE(NEW."paymentStatus", ''));
  IF v_status NOT IN ('PAID', 'PARTIAL', 'UNPAID') THEN
    v_status := CASE WHEN v_paid >= v_total AND v_total > 0 THEN 'PAID'
                     WHEN v_paid > 0 THEN 'PARTIAL'
                     ELSE 'UNPAID' END;
  END IF;

  UPDATE public.invoices
     SET paid_amount = v_paid, payment_status = v_status
   WHERE tenant_id = NEW.tenant_id
     AND (id = 'INV-' || NEW.id OR sale_id = NEW.id)
     AND deleted_at IS NULL
     AND (paid_amount IS DISTINCT FROM v_paid OR payment_status IS DISTINCT FROM v_status);

  RETURN NULL;
END;
$$;

REVOKE ALL ON FUNCTION public.tg_sales_invoice_follows_bill() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_sales_invoice_follows_bill ON public.sales;
CREATE TRIGGER trg_sales_invoice_follows_bill
  AFTER UPDATE ON public.sales
  FOR EACH ROW
  WHEN (OLD."paidAmount"    IS DISTINCT FROM NEW."paidAmount"
     OR OLD."paymentStatus" IS DISTINCT FROM NEW."paymentStatus"
     OR (OLD.voided_at IS NULL) <> (NEW.voided_at IS NULL))
  EXECUTE FUNCTION public.tg_sales_invoice_follows_bill();
