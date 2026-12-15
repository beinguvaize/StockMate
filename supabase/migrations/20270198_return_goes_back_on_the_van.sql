-- ============================================================================
-- A return of a van bill puts the goods back on the van
-- ============================================================================
--
-- The fault: since 20270194 a return goes back to the warehouse the bill was
-- sold from, but a VAN bill (sales.location_id is a VEHICLE location) still
-- went to the shop's oldest warehouse. The van sale took the units off the
-- van's stock; the return put them in the warehouse. The van showed fewer
-- units than it carried and the warehouse more.
--
-- How van stock is kept (read from production on 14 Dec 2026):
--   * A van is an inventory_locations row (type VEHICLE, reference_id = the
--     vehicle id). Its stock is inventory_balances at that location, like a
--     warehouse. Load/unload move units warehouse <-> van
--     (transfer_inventory_atomic / adjust_inventory_atomic pairs).
--   * dispatch_vehicle_route opens a route (status ACTIVE) and moves no
--     stock; lock_van_opening_stock snapshots the van's balances into
--     van_trip_stock_log.
--   * A van sale is process_sale with p_location_id = the van: it takes the
--     units off inventory_balances at the van (sale_type VAN_SALE, route_id,
--     location_id = the van). Batches are drawn shop-wide, as for any bill.
--   * End trip (reconcile_vehicle_route) sets the route RECONCILED and moves
--     only the quantities the user chooses to take off, van -> oldest
--     warehouse. Stock left on the van stays there for the next trip.
--   * van_trip_stock_log's sold/returned columns, submit_van_eod and
--     vehicle_stock_movements are not read by the web or phone apps (no
--     function writes sold_qty or returned_qty); nothing reconciles the van
--     against them. So a return onto the van cannot throw a reconciliation
--     off; it only makes the van's balance right again.
--
-- The rule (process_sales_return), the mirror of the van sale:
--   * A bill whose location is a live VEHICLE location of the shop: the goods
--     go back on that van -- unless the van is deleted (vehicles.deleted_at),
--     the van location is deleted, or the bill's route is closed
--     (RECONCILED, COMPLETED, CLOSED or CANCELLED), deleted, or not found.
--     A van bill with no route (a van sale outside a trip) goes back on the
--     van while the van is live.
--   * In every fallback case: today's behaviour, the shop's oldest warehouse.
--   * Warehouse bills, bills with no location and returns with no bill are
--     unchanged (20270194).
--   * The units that go through adjust_inventory_atomic (no batch to put
--     them back on) are now tagged movement type RETURN; that argument is
--     read only for a VEHICLE location (vehicle_stock_movements), where the
--     reason text "Sales return: ..." used to be classified as SALE.
--   * The place is recorded in sales_returns.restock_location_id, as in
--     20270194, so reverse_sales_return (unchanged) takes the units off the
--     same van on undo.
--
-- Existing rows: none is rewritten. Returns already recorded keep their
-- restock_location_id and are undone from where they put the stock.
--
-- Same signature, CREATE OR REPLACE: no new overload; owner, grants,
-- SECURITY DEFINER, volatility and settings checked unchanged below. Patched
-- by anchor, with an md5 guard on production's current body. The cost rule
-- and process_sale are untouched.
-- ============================================================================

COMMENT ON COLUMN public.sales_returns.restock_location_id IS
  'Location this return put its stock back into (20270194: the bill''s warehouse; 20270198: the bill''s van while the van and its route are open); reverse_sales_return takes it from here. NULL: recorded before 20270194, put back in the oldest warehouse.';

DO $patch$
DECLARE
  v_sig   text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
  v_def   text;
  v_acl   aclitem[];
  v_owner oid;
  v_vol   "char";
  v_conf  text[];
  v_md5   text;
  -- live body -> body this patch must give
  v_ok    text[][] := ARRAY[
    ['f04ca96f967e1866d1f00e9102e33b90', '1857d19624c1cc7603fac873f79918d7']];      -- production (20270194 + 20270196)
  v_want  text;
  a text[][] := ARRAY[
    [E'  -- return_restocks_bill_location (20270194): the goods go back to the\n'
     || E'  -- warehouse the bill was sold from (sales.location_id). The oldest\n'
     || E'  -- warehouse, as before, when there is no bill, the bill has no\n'
     || E'  -- location, or it is a van or a deleted warehouse. Recorded on the\n'
     || E'  -- return (restock_location_id); reverse_sales_return takes it from there.\n'
     || E'  SELECT l.id INTO v_location\n'
     || E'    FROM public.sales s\n'
     || E'    JOIN public.inventory_locations l\n'
     || E'      ON l.id = s.location_id AND l.tenant_id = s.tenant_id\n'
     || E'     AND l.type = ''WAREHOUSE'' AND l.deleted_at IS NULL\n'
     || E'   WHERE p_sale_id IS NOT NULL AND s.id = p_sale_id AND s.tenant_id = p_tenant_id;\n'
     || E'  IF v_location IS NULL THEN\n',
     E'  -- return_restocks_bill_location (20270194): the goods go back to the\n'
     || E'  -- warehouse the bill was sold from (sales.location_id).\n'
     || E'  -- return_goes_back_on_the_van (20270198): a van bill''s goods go back\n'
     || E'  -- on that van, the mirror of the van sale, while the van and its\n'
     || E'  -- location are live and the bill''s route (if any) is not closed.\n'
     || E'  -- The oldest warehouse, as before, when there is no bill, the bill has\n'
     || E'  -- no location, a deleted warehouse, or a van that is gone or whose\n'
     || E'  -- route is closed. Recorded on the return (restock_location_id);\n'
     || E'  -- reverse_sales_return takes it from there.\n'
     || E'  SELECT l.id INTO v_location\n'
     || E'    FROM public.sales s\n'
     || E'    JOIN public.inventory_locations l\n'
     || E'      ON l.id = s.location_id AND l.tenant_id = s.tenant_id\n'
     || E'     AND l.type = ''WAREHOUSE'' AND l.deleted_at IS NULL\n'
     || E'   WHERE p_sale_id IS NOT NULL AND s.id = p_sale_id AND s.tenant_id = p_tenant_id;\n'
     || E'  IF v_location IS NULL AND p_sale_id IS NOT NULL THEN\n'
     || E'    SELECT l.id INTO v_location\n'
     || E'      FROM public.sales s\n'
     || E'      JOIN public.inventory_locations l\n'
     || E'        ON l.id = s.location_id AND l.tenant_id = s.tenant_id\n'
     || E'       AND l.type = ''VEHICLE'' AND l.deleted_at IS NULL\n'
     || E'     WHERE s.id = p_sale_id AND s.tenant_id = p_tenant_id\n'
     || E'       AND NOT EXISTS (SELECT 1 FROM public.vehicles v\n'
     || E'                        WHERE v.tenant_id = s.tenant_id AND v.id = l.reference_id\n'
     || E'                          AND v.deleted_at IS NOT NULL)\n'
     || E'       AND (NULLIF(btrim(COALESCE(s.route_id, '''')), '''') IS NULL\n'
     || E'            OR EXISTS (SELECT 1 FROM public.routes r\n'
     || E'                        WHERE r.id = s.route_id AND r.tenant_id = s.tenant_id\n'
     || E'                          AND r.deleted_at IS NULL\n'
     || E'                          AND UPPER(COALESCE(r.status, '''')) NOT IN\n'
     || E'                              (''RECONCILED'', ''COMPLETED'', ''CLOSED'', ''CANCELLED'')));\n'
     || E'  END IF;\n'
     || E'  IF v_location IS NULL THEN\n'],
    [E'''system'', p_tenant_id, NULL, p_id, ''SALES_RETURN'', true, NULL);',
     E'''system'', p_tenant_id, ''RETURN'', p_id, ''SALES_RETURN'', true, NULL);']];
  i int;
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) <> 1
     OR to_regprocedure(v_sig) IS NULL THEN
    RAISE EXCEPTION 'process_sales_return is not the one 12-parameter function: resolve that first';
  END IF;
  SELECT md5(prosrc), proowner, proacl, provolatile, proconfig INTO v_md5, v_owner, v_acl, v_vol, v_conf
    FROM pg_proc WHERE oid = v_sig::regprocedure;
  IF v_md5 IN (SELECT v_ok[j][2] FROM generate_subscripts(v_ok, 1) j) THEN
    RAISE EXCEPTION 'process_sales_return already puts van returns back on the van (20270198)';
  END IF;
  SELECT v_ok[j][2] INTO v_want FROM generate_subscripts(v_ok, 1) j WHERE v_ok[j][1] = v_md5;
  IF v_want IS NULL THEN
    RAISE EXCEPTION 'process_sales_return is not production''s body (md5 %); re-anchor 20270198', v_md5;
  END IF;
  v_def := pg_get_functiondef(v_sig::regprocedure);
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION 'process_sales_return anchor % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;

  EXECUTE v_def;

  IF (SELECT count(*) FROM pg_proc WHERE proname = 'process_sales_return' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'process_sales_return: a second signature appeared';
  END IF;
  IF (SELECT ROW(proowner, provolatile, prosecdef, proconfig) FROM pg_proc WHERE oid = v_sig::regprocedure)
     IS DISTINCT FROM ROW(v_owner, v_vol, true, v_conf) THEN
    RAISE EXCEPTION 'process_sales_return: owner, volatility, SECURITY DEFINER or settings changed';
  END IF;
  IF (SELECT array_agg(x::text ORDER BY x::text) FROM pg_proc p, unnest(p.proacl) x WHERE p.oid = v_sig::regprocedure)
     IS DISTINCT FROM (SELECT array_agg(x::text ORDER BY x::text) FROM unnest(v_acl) x) THEN
    RAISE EXCEPTION 'process_sales_return grants changed';
  END IF;
  IF has_function_privilege('anon', v_sig::regprocedure, 'EXECUTE')
     OR NOT has_function_privilege('authenticated', v_sig::regprocedure, 'EXECUTE') THEN
    RAISE EXCEPTION 'process_sales_return: EXECUTE grants wrong';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure) IS DISTINCT FROM v_want THEN
    RAISE EXCEPTION 'process_sales_return: patched body is not the reviewed one (md5 %)',
      (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig::regprocedure);
  END IF;
END $patch$;

NOTIFY pgrst, 'reload schema';
