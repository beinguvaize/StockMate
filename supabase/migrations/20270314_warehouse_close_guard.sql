-- A shop's main warehouse, or one that still holds stock, cannot be closed.
--
-- "Delete" on Settings, Locations only sets inventory_locations.deleted_at. Sales, purchases,
-- returns and counts that name no place take the shop's warehouse without looking at that
-- column, so with the oldest one closed new stock went in and out of a place no screen shows;
-- and stock left in any closed warehouse stayed counted but could not be moved out.
--
-- Now closing a warehouse is refused, with what to do first, when
--   * no open warehouse of the shop is older: it is the main one, also when it is the only
--     one (a new one made later would not take its place). It can be renamed;
--   * it holds stock of an item that is still in the list. Stock rows of deleted items do not
--     count: nobody could move them.
--
-- A trigger, so every app and the desktop's queue meet it, and DELETE too: soft_delete_row
-- turns that into this same update.
--   * A restore puts places back as they were: stands aside.
--   * A shop that is itself deleted, or being removed: stands aside.
--   * Vans, opening one again, renaming: not looked at. Warehouses closed before: unchanged.
-- Not covered: stock entered in the same instant as its warehouse is closed.
--
-- No function, row, policy or grant that exists today changes. Run twice, the second run
-- changes nothing.
-- Check: supabase/tests/warehouse_close_guard_check.sql
-- Undo:  supabase/tests/warehouse_close_guard_undo.sql
-- Test:  supabase/tests/warehouse_close_guard_local.sh

SET LOCAL lock_timeout = '3s';

CREATE OR REPLACE FUNCTION public.refuse_warehouse_close()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_held text;
  v_n    int;
BEGIN
  IF public.is_restoring()
     OR NOT EXISTS (SELECT 1 FROM public.tenants WHERE id = OLD.tenant_id AND deleted_at IS NULL) THEN
    RETURN NEW;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.inventory_locations
                  WHERE tenant_id = OLD.tenant_id AND type = 'WAREHOUSE' AND deleted_at IS NULL AND id <> OLD.id
                    AND created_at < COALESCE(OLD.created_at, 'infinity')) THEN
    RAISE EXCEPTION USING
      MESSAGE = format('%s is your main warehouse: sales and purchases use it, so it cannot be deleted. If your store has moved, rename it instead.', OLD.name),
      HINT    = 'WAREHOUSE_IS_MAIN';
  END IF;

  -- Waits for a stock change that is under way in this warehouse, then counts.
  PERFORM 1 FROM public.inventory_balances
    WHERE location_id = OLD.id AND tenant_id = OLD.tenant_id
    ORDER BY product_id COLLATE "C" FOR UPDATE;
  SELECT count(*), string_agg(format('%s (%s)', name, q), ', ' ORDER BY rn) FILTER (WHERE rn <= 3)
    INTO v_n, v_held
    FROM (SELECT p.name, trim_scale(ROUND(b.quantity::numeric, 3)) AS q, row_number() OVER (ORDER BY p.name, p.id) AS rn
            FROM public.inventory_balances b JOIN public.products p ON p.id = b.product_id AND p.tenant_id = b.tenant_id
           WHERE b.location_id = OLD.id AND b.tenant_id = OLD.tenant_id AND b.deleted_at IS NULL
             AND p.deleted_at IS NULL AND ROUND(b.quantity::numeric, 3) > 0) z;
  IF v_n > 0 THEN
    RAISE EXCEPTION USING
      MESSAGE = format('%s still holds stock: %s%s. Move it to another place first (Inventory, Transfer stock), then delete it.',
                       OLD.name, v_held, CASE WHEN v_n > 3 THEN format(' and %s more', v_n - 3) ELSE '' END),
      HINT    = 'WAREHOUSE_HOLDS_STOCK';
  END IF;
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.refuse_warehouse_close() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_refuse_warehouse_close ON public.inventory_locations;
CREATE TRIGGER trg_refuse_warehouse_close
  BEFORE UPDATE OF deleted_at ON public.inventory_locations
  FOR EACH ROW
  WHEN (OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL AND OLD.type = 'WAREHOUSE')
  EXECUTE FUNCTION public.refuse_warehouse_close();
