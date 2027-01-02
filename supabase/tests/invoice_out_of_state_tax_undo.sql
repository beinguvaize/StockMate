-- Undo of 20270251. Marks already set stay as they are.
SET lock_timeout = '10s';
DROP TRIGGER IF EXISTS trg_invoices_out_of_state ON public.invoices;
DROP FUNCTION IF EXISTS public.tg_invoices_out_of_state();
