-- ============================================================================
-- The van stock log: an id no two lines can share
-- ============================================================================
--
-- vehicle_stock_movements.id is filled by its column default: the second plus 6 hex
-- digits, 16,777,216 ids a second. Two lines of one second can draw the same id; the
-- van load, unload or trip end that wrote the second one is then refused (23505) and
-- written not at all, and can be sent again. Rare, but nobody at the counter can see
-- why. The id now ends in a uuid, as movement_log's does since 20270262.
--
-- Only the default changes: no row, no function. Nothing reads a meaning from the id.
-- Stands on its own: before or after 20270262 and 20270265.
--
-- Undo: supabase/tests/van_log_full_ids_undo.sql
-- Test: supabase/tests/van_log_full_ids_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

ALTER TABLE public.vehicle_stock_movements
  ALTER COLUMN id SET DEFAULT 'VSM-' || floor(extract(epoch FROM now())) || '-' || gen_random_uuid();
