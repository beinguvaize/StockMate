-- 20270314, before and after the apply. Reads only.
-- before: guard = 0, body empty. after: guard = 1, body = f08fc39da9e62a69e4d3bc236a181637, apps_can_call = f.
-- closed_warehouses: shops that closed one before this; the guard leaves them as they are.
SELECT (SELECT count(*) FROM pg_trigger WHERE tgname = 'trg_refuse_warehouse_close' AND tgenabled = 'O') AS guard,
       (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.refuse_warehouse_close()')) AS body,
       (SELECT has_function_privilege('authenticated', oid, 'EXECUTE') FROM pg_proc WHERE oid = to_regprocedure('public.refuse_warehouse_close()')) AS apps_can_call,
       (SELECT count(DISTINCT tenant_id) FROM public.inventory_locations WHERE type = 'WAREHOUSE' AND deleted_at IS NOT NULL) AS closed_warehouses;
