-- Undo 20270260. Counts already saved stay: they are ordinary stock movements.
-- First take away any screen that calls it.
DROP FUNCTION IF EXISTS public.set_inventory_count(uuid, text, numeric, text, text, uuid, numeric);
NOTIFY pgrst, 'reload schema';
