-- A credit bill with payments on it cannot be made a cash bill.
--
-- A client can pay part of a credit bill at the counter, or later with Record payment. That money
-- is in the cash book as the client's payment. Edit bill could then turn the bill to Cash, UPI,
-- Card or Bank: the whole amount went into the cash book as the bill's own money, and what the
-- client had paid was in it twice. The same when the client was taken off the bill, or changed,
-- while a payment of that client was on it.
--
-- Now the edit is refused, with what to do instead, when the bill is not on Credit after it and
--   * the client stays: it was on Credit and holds money that receipt_paid does not count.
--     Payments of Collect payment for this bill are in receipt_paid; the cash book leaves them
--     out by itself, so they are no reason to refuse;
--   * the client is taken off or changed: any payment of that client is on it.
-- Nothing is written: the bill, its items, stock and money stay as they were.
--
-- A trigger, so edit_sale is untouched and every way to change a bill meets it. It looks only
-- when the payment method or the client of a bill really changes.
--   * A restore puts bills back as they were: stands aside.
--   * Voided and deleted bills, and bills of no client: not looked at.
--
-- No function, row, policy or grant that exists today changes. Run twice, the second run changes
-- nothing. Can go in before or after 20270223 to 20270277 and 20270313.
-- Check: supabase/tests/credit_bill_payments_guard_check.sql
-- Undo:  supabase/tests/credit_bill_payments_guard_undo.sql
-- Test:  supabase/tests/credit_bill_payments_guard_local.sh

SET LOCAL lock_timeout = '3s';

CREATE OR REPLACE FUNCTION public.refuse_credit_bill_payments_twice()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_moved  boolean := NEW."shopId" IS DISTINCT FROM OLD."shopId";
  v_credit boolean := UPPER(COALESCE(OLD."paymentMethod", 'CASH')) = 'CREDIT';
  v_paid   numeric;
BEGIN
  IF public.is_restoring()
     OR NOT EXISTS (SELECT 1 FROM public.clients WHERE id = OLD."shopId" AND tenant_id = OLD.tenant_id) THEN
    RETURN NEW;
  END IF;

  v_paid := ROUND((CASE WHEN v_credit AND v_moved THEN COALESCE(OLD."paidAmount", 0)
                        WHEN v_credit THEN COALESCE(OLD."paidAmount", 0) - COALESCE(OLD.receipt_paid, 0)
                        WHEN v_moved THEN COALESCE(OLD.receipt_paid, 0)
                        ELSE 0 END)::numeric, 2);
  IF v_paid > 0 THEN
    RAISE EXCEPTION USING
      MESSAGE = chr(8377) || to_char(v_paid, 'FM999999999990.00')
                || CASE WHEN NOT v_credit THEN ' was already received from the client on this bill. Keep the client on it.'
                        WHEN v_moved THEN ' was already received on this credit bill. Keep the client and Credit, and record the rest with Collect payment.'
                        ELSE ' was already received on this credit bill. Keep it on Credit and record the rest with Collect payment.' END
                || ' If that payment was a mistake, delete it first, then edit the bill.',
      HINT    = 'PAYMENTS_ON_CREDIT_BILL';
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.refuse_credit_bill_payments_twice() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_refuse_credit_bill_payments_twice ON public.sales;
CREATE TRIGGER trg_refuse_credit_bill_payments_twice
  BEFORE UPDATE OF "paymentMethod", "shopId" ON public.sales
  FOR EACH ROW
  WHEN (UPPER(COALESCE(NEW."paymentMethod", 'CASH')) <> 'CREDIT'
        AND NEW.deleted_at IS NULL AND NEW.voided_at IS NULL
        AND (NEW."paymentMethod" IS DISTINCT FROM OLD."paymentMethod" OR NEW."shopId" IS DISTINCT FROM OLD."shopId"))
  EXECUTE FUNCTION public.refuse_credit_bill_payments_twice();
