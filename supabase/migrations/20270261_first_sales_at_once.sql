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
-- Not changed: the UPDATE, the movement, the batches taken, the cost and
-- totalCogs, costPrice, profit. The rest of each body is compared with the old
-- one below, and the cost part (from "v_remaining := item.quantity;" to the
-- totalCogs write) by md5 on its own.
--
-- One case would behave differently: a balance row of the same place and
-- product filed under ANOTHER shop (or none). There the old line refused the
-- sale; the new one would let it through without taking stock. The migration
-- stops if there is such a row, or a third unique key.
--
-- Each body is read from the database this runs on and the line must be there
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
  c_cost constant text := 'v_remaining := item\.quantity;.*"totalCogs"\s*= v_total_cogs';
  r      record;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_now  text;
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
    IF position(c_old IN v_src) = 0 AND position(c_new IN v_src) > 0 THEN
      RAISE NOTICE '% already has it', r.fn;
      CONTINUE;
    END IF;
    IF (length(v_src) - length(replace(v_src, c_old, ''))) <> length(c_old)
       OR v_src !~ ('INSERT INTO public\.inventory_balances \(location_id, product_id, quantity, tenant_id\)\s+VALUES \([^;]*\)\s+'
                    || 'ON CONFLICT \(location_id, product_id, tenant_id\) DO NOTHING;')
       OR position(c_new IN v_src) > 0
       OR v_src !~ c_cost THEN
      RAISE EXCEPTION '% does not look as expected (the line once, then the cost part); nothing changed', r.fn;
    END IF;

    EXECUTE replace(pg_get_functiondef(v_oid), c_old, c_new);

    SELECT prosrc INTO v_now FROM pg_proc WHERE oid = v_oid;
    IF replace(v_now, c_new, c_old) IS DISTINCT FROM v_src OR v_now = v_src THEN
      RAISE EXCEPTION '%: more than the one line changed', r.fn;
    END IF;
    IF md5(substring(v_now FROM c_cost)) IS DISTINCT FROM md5(substring(v_src FROM c_cost)) THEN
      RAISE EXCEPTION '%: the cost part changed', r.fn;
    END IF;
    IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta
       OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn) <> 1 THEN
      RAISE EXCEPTION '%: owner, grants, settings or signature changed', r.fn;
    END IF;
    RAISE NOTICE '%: one line changed; cost part md5 % before and after', r.fn, md5(substring(v_now FROM c_cost));
  END LOOP;
END
$patch$;

NOTIFY pgrst, 'reload schema';
