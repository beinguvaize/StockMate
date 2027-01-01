-- NOT a test: the undo of 20270315. No row was changed by it.
SET LOCAL lock_timeout = '3s';
DROP TRIGGER IF EXISTS trg_refuse_credit_bill_payments_twice ON public.sales;
DROP FUNCTION IF EXISTS public.refuse_credit_bill_payments_twice();
