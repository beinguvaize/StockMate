-- READ-ONLY. Run just before and just after 20270306; nothing is written.
-- Counts only: no names, no amounts.
--
-- before: body = one of
--   6f57bd910b4cdae15e6869403aaddf43  as 20270205 left it
--   959b20d7e3d8ddc1d07105e2127122f3  after 20270272 and 20270274
-- after:  body = 117d5f42e317751096c6afe090569ea0; every other column but the next the same.
--
-- qty_body before: 5cca97d5863f79edd3519f3a747a7eb8, after: 10d2d89cf9bf175da377824739956466
SELECT md5(p.prosrc) AS body,
       (SELECT string_agg(md5(x.prosrc), ',') FROM pg_proc x WHERE x.pronamespace = 'public'::regnamespace AND x.proname = 'set_production_order_qty') AS qty_body,
       (SELECT count(*) FROM pg_proc x WHERE x.pronamespace = 'public'::regnamespace AND x.proname = 'complete_production_order') AS versions,
       p.prosecdef AS definer, p.proconfig AS settings, p.proacl AS grants,
       has_function_privilege('anon', p.oid, 'EXECUTE') AS signed_out_can_run,
       -- one md5 for the sale and cost functions this must leave alone
       (SELECT md5(string_agg(x.proname || md5(x.prosrc), ',' ORDER BY x.proname, x.oid)) FROM pg_proc x
         WHERE x.pronamespace = 'public'::regnamespace AND x.proname IN ('process_sale', 'edit_sale', 'dispatch_sale', 'void_sale', 'process_sales_return',
               'consume_fifo', 'recompute_product_cost', 'adjust_inventory_atomic', 'process_purchase')) AS other_functions,
       -- 0 completed orders: nothing was costed by the old rule. Others are left as they are.
       (SELECT count(*) FROM public.production_orders WHERE status = 'COMPLETED') AS completed_orders,
       (SELECT count(*) FROM public.production_orders WHERE status <> 'COMPLETED' AND deleted_at IS NULL) AS open_drafts,
       (SELECT count(*) FROM public.product_batches WHERE origin = 'PRODUCTION') AS production_batches
  FROM pg_proc p
 WHERE p.oid = to_regprocedure('public.complete_production_order(uuid,uuid)');
