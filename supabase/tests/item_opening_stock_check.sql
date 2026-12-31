-- READ-ONLY. Run just before and just after 20270310; nothing is written. Counts only.
--
--                       before    after
-- function_body         (null)    e0ad75648713629a324e170fe3dc653e
-- trigger_def           (null)    CREATE TRIGGER trg_open_item_stock AFTER INSERT ON public.products ... open_item_stock()
-- app_can_run           (null)    f
-- places_missing        0         0         live shops with no warehouse: apply 20270309 first
-- stock_and_no_balance  N         N         no rows are changed; it must not grow afterwards
SELECT (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.open_item_stock()')) AS function_body,
       (SELECT pg_get_triggerdef(oid) FROM pg_trigger WHERE tgname = 'trg_open_item_stock' AND tgrelid = 'public.products'::regclass AND tgenabled = 'O') AS trigger_def,
       (SELECT has_function_privilege('authenticated', oid, 'EXECUTE') OR has_function_privilege('anon', oid, 'EXECUTE')
          FROM pg_proc WHERE oid = to_regprocedure('public.open_item_stock()')) AS app_can_run,
       (SELECT count(*) FROM public.tenants t WHERE t.deleted_at IS NULL
           AND NOT EXISTS (SELECT 1 FROM public.inventory_locations l WHERE l.tenant_id = t.id AND l.type = 'WAREHOUSE')) AS places_missing,
       (SELECT count(*) FROM public.products p WHERE p.deleted_at IS NULL AND p.stock > 0 AND p.product_type IS DISTINCT FROM 'SERVICE'
           AND NOT EXISTS (SELECT 1 FROM public.inventory_balances b WHERE b.product_id = p.id)) AS stock_and_no_balance;
