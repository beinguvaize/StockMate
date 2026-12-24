-- ============================================================================
-- The first sales of a product, made at the same moment, all go through
-- ============================================================================
--
-- The fault: a product with no inventory_balances row at the place it is sold
-- from gets one from its first sale. inventory_balances has two unique keys:
--   inventory_balances_location_id_product_id_tenant_id_key (location_id, product_id, tenant_id)
--   uq_inventory_balances_product_location                  (product_id, location_id)
-- and process_sale says ON CONFLICT for the first only. When two tills make
-- the row in the same instant, the loser can meet the second key instead and
-- the whole bill fails: duplicate key value violates unique constraint.
-- Nothing is written, the till can send the bill again; but a sale is refused
-- for no reason a shop can see. dispatch_sale has the same line.
--
-- The change is that one line in each of the two functions:
--   -      ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;
--   +      ON CONFLICT DO NOTHING;
-- The loser now waits for the winner on either key, finds the row there and
-- goes on to the UPDATE below it, which takes its own units off.
--
-- And a guard right after that UPDATE. A balance row of the same place and
-- product filed under ANOTHER shop (or none) also meets the second key: the old
-- line refused the sale there, the new line alone would let it through with no
-- stock taken. So when the UPDATE found no row of this shop although a row of
-- that place and product exists, the bill is refused and nothing is written.
-- A service has no balance row at all and passes, as before.
--
-- Not changed: the UPDATE, the movement, the batches taken, the cost and
-- totalCogs, costPrice, profit. The rest of each body is compared with the old
-- one below, and the cost part (from "v_remaining := item.quantity;" to the
-- totalCogs write) by md5 on its own.
--
-- The migration stops if a balance row is filed under another shop than its
-- product today, or if the table has a third unique key.
--
-- Each body is read from the database this runs on and both lines must be there
-- exactly once, so it does not matter which of the open changes to process_sale
-- are applied before it. Same signatures, CREATE OR REPLACE: owner, grants,
-- SECURITY DEFINER, volatility and settings are checked. Run twice, the second
-- run changes nothing. No table, trigger or row changes.
--
-- Undo: supabase/tests/first_sales_at_once_undo.sql (exact)
-- Test: supabase/tests/first_sales_at_once_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  c_old constant text := 'ON CONFLICT (location_id, product_id, tenant_id) DO NOTHING;';
  c_new constant text := 'ON CONFLICT DO NOTHING;';
  c_guard constant text := $guard$
      -- first_sales_at_once (20270261): no row of this shop was updated though the
      -- place has one for this product: refuse, never save a bill that takes no stock.
      IF NOT FOUND AND EXISTS (SELECT 1 FROM public.inventory_balances
           WHERE location_id = v_source_location AND product_id = item.id) THEN
        RAISE EXCEPTION 'The stock record of % at this place is filed under another shop, so the bill was not saved.', COALESCE(item.name, item.id)
          USING HINT = 'STOCK_ROW_OF_ANOTHER_SHOP';
      END IF;$guard$;
  -- the end of the UPDATE that takes the units off, right after the line above
  c_take constant text := 'UPDATE public\.inventory_balances\s+SET quantity = GREATEST\(0, quantity - item\.quantity\), updated_at = NOW\(\)\s+'
                       || 'WHERE location_id = v_source_location AND product_id = item\.id AND tenant_id = [a-z_.]+;';
  c_cost constant text := 'v_remaining := item\.quantity;.*"totalCogs"\s*= v_total_cogs';
  r      record;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_now  text;
  v_take text;
  v_meta text;
BEGIN
  SELECT count(*) INTO v_n FROM pg_index
   WHERE indrelid = 'public.inventory_balances'::regclass AND indisunique AND NOT indisprimary;
  IF v_n <> 2 THEN
    RAISE EXCEPTION 'inventory_balances has % unique keys besides its id, not the 2 this was written on; nothing changed', v_n;
  END IF;
  SELECT count(*) INTO v_n FROM public.inventory_balances b
    JOIN public.products p ON p.id = b.product_id
   WHERE b.tenant_id IS DISTINCT FROM p.tenant_id;
  IF v_n > 0 THEN
    RAISE EXCEPTION '% balance rows are filed under another shop than their product: look at them first; nothing changed', v_n;
  END IF;

  FOR r IN SELECT * FROM (VALUES ('process_sale'), ('dispatch_sale')) f(fn) LOOP
    SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc
     WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n <> 1 THEN
      RAISE EXCEPTION '% has % versions here, not one; nothing changed', r.fn, v_n;
    END IF;
    SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid))
      INTO v_src, v_meta FROM pg_proc WHERE oid = v_oid;
    IF position(c_old IN v_src) = 0 AND position(c_new IN v_src) > 0 AND position(c_guard IN v_src) > 0 THEN
      RAISE NOTICE '% already has it', r.fn;
      CONTINUE;
    END IF;
    IF (length(v_src) - length(replace(v_src, c_old, ''))) <> length(c_old)
       OR v_src !~ ('INSERT INTO public\.inventory_balances \(location_id, product_id, quantity, tenant_id\)\s+VALUES \([^;]*\)\s+'
                    || 'ON CONFLICT \(location_id, product_id, tenant_id\) DO NOTHING;\s+' || c_take)
       OR (SELECT count(*) FROM regexp_matches(v_src, c_take, 'g')) <> 1
       OR position('20270261' IN v_src) > 0
       OR position(c_new IN v_src) > 0
       OR v_src !~ c_cost THEN
      RAISE EXCEPTION '% does not look as expected (the line and the UPDATE after it once, then the cost part); nothing changed', r.fn;
    END IF;

    v_take := substring(v_src FROM c_take);
    EXECUTE replace(replace(pg_get_functiondef(v_oid), c_old, c_new), v_take, v_take || c_guard);

    SELECT prosrc INTO v_now FROM pg_proc WHERE oid = v_oid;
    IF position(v_take || c_guard IN v_now) = 0
       OR replace(replace(v_now, c_guard, ''), c_new, c_old) IS DISTINCT FROM v_src THEN
      RAISE EXCEPTION '%: more than the one line and the guard changed', r.fn;
    END IF;
    IF md5(substring(v_now FROM c_cost)) IS DISTINCT FROM md5(substring(v_src FROM c_cost)) THEN
      RAISE EXCEPTION '%: the cost part changed', r.fn;
    END IF;
    IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta
       OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn) <> 1 THEN
      RAISE EXCEPTION '%: owner, grants, settings or signature changed', r.fn;
    END IF;
    RAISE NOTICE '%: one line changed, guard added; cost part md5 % before and after', r.fn, md5(substring(v_now FROM c_cost));
  END LOOP;
END
$patch$;

NOTIFY pgrst, 'reload schema';
