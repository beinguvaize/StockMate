-- UNDO 20270241 (exact reverse: the trigger and its function; nothing else
-- was changed)
DO $undo$
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF to_regprocedure('public.tg_client_payment_row_rules()') IS NULL THEN
    RAISE EXCEPTION '20270241 is not applied';
  END IF;
END $undo$;
DROP TRIGGER trg_client_payments_row_rules ON public.client_payments;
DROP FUNCTION public.tg_client_payment_row_rules();
