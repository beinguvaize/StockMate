-- Undo of 20270286_purchase_one_lot.sql. Dates already put on a lot stay on it.
SET LOCAL lock_timeout = '10s';
DROP TRIGGER IF EXISTS trg_purchase_one_lot ON public.product_batches;
DROP FUNCTION IF EXISTS public.tg_purchase_one_lot();
