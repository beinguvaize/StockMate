-- NOT a test: the undo of 20270314. No row was changed by it.
SET LOCAL lock_timeout = '3s';
DROP TRIGGER IF EXISTS trg_refuse_warehouse_close ON public.inventory_locations;
DROP FUNCTION IF EXISTS public.refuse_warehouse_close();
