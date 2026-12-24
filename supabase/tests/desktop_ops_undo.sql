-- Undo 20270254_desktop_ops. Run as one transaction.
-- It stops if the desktop has already sent work: desktop_ops is what keeps a
-- repeat from being done twice, and the owner's list may hold refused work.
SET LOCAL lock_timeout = '10s';
DO $u$
DECLARE v_src text;
BEGIN
  IF EXISTS (SELECT 1 FROM public.desktop_ops) THEN
    RAISE EXCEPTION 'desktop_ops is not empty: switch the desktop sending off and deal with its work first';
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname LIKE '\_desktop\_do\_%') THEN
    RAISE EXCEPTION 'a later desktop step is still installed: undo that first';
  END IF;
  SELECT prosrc INTO v_src FROM pg_proc WHERE proname = 'shop_backup_excluded' AND pronamespace = 'public'::regnamespace;
  IF position(', ''desktop_ops''' in v_src) = 0 THEN RAISE EXCEPTION 'desktop_ops is not in shop_backup_excluded'; END IF;
  EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, ', ''desktop_ops''', ''));
END $u$;
DROP FUNCTION public.desktop_send(jsonb);
DROP TABLE public.desktop_ops;
-- Fails, and so changes nothing, if the list holds a row only the desktop makes.
ALTER TABLE public.till_bill_exceptions
  DROP CONSTRAINT till_bill_exceptions_op_check,
  DROP CONSTRAINT till_bill_exceptions_kind_check,
  ADD CONSTRAINT till_bill_exceptions_op_check CHECK (op IN ('SALE', 'VOID', 'RETURN', 'SHIFT_OPEN', 'SHIFT_CLOSE')),
  ADD CONSTRAINT till_bill_exceptions_kind_check CHECK (kind IN ('REFUSED', 'STOCK_BELOW_ZERO', 'CREDIT_LIMIT_PASSED',
    'TOTAL_DIFFERS', 'TENDER_BOOKED_DIFFERENTLY', 'SALE_TIME_NOT_KEPT', 'DUPLICATE_DIFFERS', 'SHIFT_DIFFERENCE'));
NOTIFY pgrst, 'reload schema';
