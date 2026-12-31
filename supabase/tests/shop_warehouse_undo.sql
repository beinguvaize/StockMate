-- Undo 20270309: new shops are made without a warehouse again (their first sale makes it).
-- The warehouses it made stay: they may hold stock by now, and are the rows a first sale
-- would have made. Runs twice without harm.
SET LOCAL lock_timeout = '10s';
DROP TRIGGER IF EXISTS trg_make_main_warehouse ON public.tenants;
DROP FUNCTION IF EXISTS public.make_main_warehouse();
