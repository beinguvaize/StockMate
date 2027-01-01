-- READ-ONLY. Run just before and just after 20270309; nothing is written. Counts only.
--
--                      before          after
-- function_body        (null)          156c64029d7e920cb95f54f20669385a
-- trigger_def          (null)          CREATE TRIGGER trg_make_main_warehouse AFTER INSERT ON public.tenants ... make_main_warehouse()
-- app_can_run          (null)          f
-- shops                S               S
-- shops_without        N               0
-- warehouses           W               W + N
-- shops_with_two_same  D               D      two or more places called Main Warehouse in one shop
-- everything else      the same before and after, unless the shops worked in between
SELECT (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.make_main_warehouse()')) AS function_body,
       (SELECT pg_get_triggerdef(oid) FROM pg_trigger WHERE tgname = 'trg_make_main_warehouse' AND tgrelid = 'public.tenants'::regclass AND tgenabled = 'O') AS trigger_def,
       (SELECT has_function_privilege('authenticated', oid, 'EXECUTE') OR has_function_privilege('anon', oid, 'EXECUTE')
          FROM pg_proc WHERE oid = to_regprocedure('public.make_main_warehouse()')) AS app_can_run,
       (SELECT count(*) FROM public.tenants WHERE deleted_at IS NULL) AS shops,
       (SELECT count(*) FROM public.tenants t WHERE t.deleted_at IS NULL
           AND NOT EXISTS (SELECT 1 FROM public.inventory_locations l WHERE l.tenant_id = t.id AND l.type = 'WAREHOUSE')) AS shops_without,
       (SELECT count(*) FROM public.inventory_locations WHERE type = 'WAREHOUSE') AS warehouses,
       (SELECT count(*) FROM (SELECT 1 FROM public.inventory_locations WHERE type = 'WAREHOUSE' AND name = 'Main Warehouse'
                               GROUP BY tenant_id HAVING count(*) > 1) d) AS shops_with_two_same,
       (SELECT count(*) FROM public.inventory_locations WHERE type <> 'WAREHOUSE') AS other_places,
       (SELECT count(*) || ' / ' || COALESCE(sum(quantity), 0) FROM public.inventory_balances) AS stock_rows,
       (SELECT COALESCE(sum(stock), 0) FROM public.products) AS stock_on_items,
       (SELECT count(*) || ' / ' || COALESCE(sum(qty_remaining * unit_cost), 0) FROM public.product_batches) AS batches,
       (SELECT count(*) FROM public.movement_log) AS movements,
       -- failures of the trigger since it went in; 0 is right
       (SELECT count(*) FROM public.platform_error_logs WHERE action = 'make_main_warehouse') AS sign_ups_that_failed;
