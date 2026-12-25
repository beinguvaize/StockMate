-- Undo of 20270269. Days closed and differences posted meanwhile stay.
-- The apps that call save_day_book cannot save a Day Book after this: put them back first.
DROP TRIGGER IF EXISTS trg_day_book_stays_closed ON public.day_book;
DROP FUNCTION IF EXISTS public.tg_day_book_stays_closed();
DROP FUNCTION IF EXISTS public.save_day_book(uuid, text, date, text, uuid, numeric, numeric, numeric, numeric, numeric, text, text, boolean);
DROP FUNCTION IF EXISTS public.day_book_stamp(uuid, date, uuid, boolean);
DROP INDEX IF EXISTS public.idx_account_transactions_tenant_date;
