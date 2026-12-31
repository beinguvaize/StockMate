-- ============================================================================
-- Every shop has a warehouse from the day it signs up
-- ============================================================================
--
-- A new shop had no place to keep stock. Its first item could not be added on the web
-- (stock goes to a place that is not there), and a purchase entered before the first
-- sale booked the money and the cost but added no stock. Only the first sale made the
-- shop's "Main Warehouse" (process_sale).
--
-- 1. A trigger on tenants makes that same row when the shop is made: same name, type and
--    columns as process_sale's, so the first sale finds it and makes no second one.
--    * Stands aside during a shop restore (app.restoring), like every trigger of a shop.
--    * It must never stop a sign-up. If it fails, the shop is made without the row, as
--      before this file, and the reason goes to platform_error_logs and the database log.
--    * A shop that already has a warehouse gets no second one.
-- 2. The same row, once, for each shop that has none now. Deleted shops are left out.
--
-- "Has none" is process_sale's own test: a warehouse deleted in Settings counts as one,
-- because sales go on using it.
--
-- Not changed: stock, cost, money, any function that was there, any other row. No plan
-- limit counts places on the server; the first one is not an extra.
--
-- A backup taken before the shop had a warehouse puts the shop back without one when it is
-- restored: its first sale then makes it, as today.
--
-- Needs nothing that is waiting to be applied. Run twice, the second run changes nothing.
-- Undo: supabase/tests/shop_warehouse_undo.sql
-- Check, before and after the apply (reads only): supabase/tests/shop_warehouse_check.sql
-- Test: supabase/tests/shop_warehouse_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.make_main_warehouse()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_state text;
  v_said  text;
BEGIN
  IF public.is_restoring() THEN
    RETURN NEW;
  END IF;

  BEGIN
    INSERT INTO public.inventory_locations (id, tenant_id, name, type)
    SELECT gen_random_uuid(), NEW.id, 'Main Warehouse', 'WAREHOUSE'
     WHERE NOT EXISTS (SELECT 1 FROM public.inventory_locations WHERE tenant_id = NEW.id AND type = 'WAREHOUSE');
  EXCEPTION WHEN OTHERS THEN
    -- The sign-up goes on; the reason is kept.
    v_state := SQLSTATE;
    v_said  := SQLERRM;
    RAISE WARNING 'make_main_warehouse: shop % has no warehouse: % %', NEW.id, v_state, v_said;
    BEGIN
      INSERT INTO public.platform_error_logs (tenant_id, module, action, error_code, error_message, severity)
      VALUES (NEW.id, 'Sign-up', 'make_main_warehouse', v_state, 'The new shop has no Main Warehouse: ' || v_said, 'High');
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING 'make_main_warehouse: not written to platform_error_logs either: % %', SQLSTATE, SQLERRM;
    END;
  END;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.make_main_warehouse() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_make_main_warehouse ON public.tenants;
CREATE TRIGGER trg_make_main_warehouse
AFTER INSERT ON public.tenants
FOR EACH ROW EXECUTE FUNCTION public.make_main_warehouse();

-- The shops of today. No first sale can make its warehouse between the look and the insert;
-- other sales go on.
DO $fill$
DECLARE
  v_made int;
BEGIN
  LOCK TABLE public.inventory_locations IN SHARE ROW EXCLUSIVE MODE;
  INSERT INTO public.inventory_locations (id, tenant_id, name, type)
  SELECT gen_random_uuid(), t.id, 'Main Warehouse', 'WAREHOUSE'
    FROM public.tenants t
   WHERE t.deleted_at IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.inventory_locations l WHERE l.tenant_id = t.id AND l.type = 'WAREHOUSE');
  GET DIAGNOSTICS v_made = ROW_COUNT;
  RAISE NOTICE '20270309: % shops got their Main Warehouse', v_made;
  IF EXISTS (SELECT 1 FROM public.tenants t WHERE t.deleted_at IS NULL
              AND NOT EXISTS (SELECT 1 FROM public.inventory_locations l WHERE l.tenant_id = t.id AND l.type = 'WAREHOUSE')) THEN
    RAISE EXCEPTION '20270309: a shop is still without a warehouse; nothing changed';
  END IF;
END
$fill$;
