-- Undo of 20270226_confirm_upi_sale.sql: the function is new, so undo drops it.
DO $u$
BEGIN
  SET LOCAL lock_timeout = '10s';
  DROP FUNCTION IF EXISTS public.confirm_upi_sale(text);
END $u$;
