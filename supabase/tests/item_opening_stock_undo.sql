-- NOT a test: the undo of 20270310. Balances and batches it opened stay: they are the shop's stock.
SET LOCAL lock_timeout = '10s';
DROP TRIGGER IF EXISTS trg_open_item_stock ON public.products;
DROP FUNCTION IF EXISTS public.open_item_stock();
