-- An item added with stock opens its stock row.
--
-- products.stock is a copy of the sum of inventory_balances. An item inserted
-- with a figure in products.stock and no balance row (the phone's Add item;
-- on the web and the desktop, the plain insert used for an item with no cost
-- or selling price, and always on the desktop) showed that stock until its
-- first movement. Then the copy was worked out again from the balances: with
-- 10 in stock, adding 5 gave 5, and selling 2 gave 0.
--
-- Now an item that arrives with stock above 0 has that stock entered through
-- adjust_inventory_atomic, with the same arguments as bulk_add_products (the
-- web's Add item): balance row, movement, and a cost batch at the item's cost
-- price, so its first sale has a cost from a batch.
--   * No cost price: the balance and the movement, no batch. That is what the
--     web's import does with such an item; a batch is never made at zero.
--   * Services, deleted items, stock of 0 or less: nothing.
--   * No double: bulk_add_products and the import insert without a stock
--     figure and enter it themselves. An item sent twice is an update the
--     second time, and this looks at inserts only.
--   * A restore puts the balances back itself: stands aside.
--   * Written by something that is not signed in to the shop (a repair, a
--     test or demo script): as before, it writes its own balances.
--   * When the stock cannot be entered, the item is refused with the reason.
--     Better than an item whose stock vanishes at its first sale.
--
-- Apply after 20270309 (every shop has a warehouse). Without it a shop with no
-- warehouse is told to make one, where before its item was saved.
-- Safe as long as no warehouse of the shop is closed: adjust_inventory_atomic picks the
-- warehouse and does not look at deleted_at, so the stock could be entered in a closed one.
-- process_sale, consume_fifo and every other function: not touched. No rows
-- change: nothing is filled in for items already there.
-- Run twice, the second run changes nothing.
-- Undo: supabase/tests/item_opening_stock_undo.sql

SET LOCAL lock_timeout = '3s';

CREATE OR REPLACE FUNCTION public.open_item_stock()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  IF public.is_restoring()
     OR NOT (COALESCE(NEW.tenant_id = public.current_tenant_id(), false) OR COALESCE(public.is_global_admin(), false))
     OR EXISTS (SELECT 1 FROM public.inventory_balances WHERE product_id = NEW.id) THEN
    RETURN NEW;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.inventory_locations
                  WHERE id = '00000000-0000-0000-0000-000000000001' OR (tenant_id = NEW.tenant_id AND type = 'WAREHOUSE')) THEN
    RAISE EXCEPTION 'The item was not saved: this shop has no warehouse to keep its stock in. Add one, or save the item with stock 0.'
      USING ERRCODE = 'foreign_key_violation';
  END IF;

  -- No EXCEPTION block here: it would make a sub-transaction, and
  -- tg_product_batches_log_movement would not see that the movement is
  -- already written in this one and write it a second time.
  PERFORM public.adjust_inventory_atomic(
    p_product_id      := NEW.id,
    p_location_id     := NULL,
    p_amount          := NEW.stock,
    p_reason          := 'Opening stock',
    p_user_id         := COALESCE(auth.uid()::text, 'system'),
    p_tenant_id       := NEW.tenant_id,
    p_consume_batches := true,
    p_unit_cost       := CASE WHEN NEW."costPrice" > 0 THEN NEW."costPrice" END
  );
  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public.open_item_stock() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS trg_open_item_stock ON public.products;
CREATE TRIGGER trg_open_item_stock
  AFTER INSERT ON public.products
  FOR EACH ROW
  WHEN (NEW.stock > 0 AND NEW.deleted_at IS NULL AND NEW.product_type IS DISTINCT FROM 'SERVICE')
  EXECUTE FUNCTION public.open_item_stock();
