-- READ-ONLY. Run just before and just after 20270312; nothing is written. Counts only.
--
--                    before        after
-- type_rule          three kinds   four, with WHOLESALE
-- sells_rule         (null)        the eight kinds
-- functions          (null)        ea966f28769bb56df0cf6325a614be61
-- app_can_run        (null)        change_business_type,set_shop_switch
-- owner_can_write    f             f        no policy lets an owner write tenants
-- everything else    the same before and after
SELECT (SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'tenants_business_type_chk') AS type_rule,
       (SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conname = 'tenants_sells_chk') AS sells_rule,
       (SELECT md5(string_agg(proname || prosrc, '' ORDER BY proname)) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
           AND proname IN ('shop_switch_defaults','shop_switches_by_hand','switches_beyond_plan','shop_of_owner','vehicles_hide_block','change_business_type','set_shop_switch')) AS functions,
       (SELECT string_agg(proname, ',' ORDER BY proname) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
           AND proname IN ('shop_switch_defaults','shop_switches_by_hand','switches_beyond_plan','shop_of_owner','vehicles_hide_block','change_business_type','set_shop_switch')
           AND has_function_privilege('authenticated', oid, 'EXECUTE')) AS app_can_run,
       (SELECT count(*) > 0 FROM pg_policies WHERE schemaname = 'public' AND tablename = 'tenants' AND cmd = 'UPDATE'
           AND COALESCE(qual, '') !~ 'is_global_admin') AS owner_can_write,
       (SELECT count(*) FROM public.tenants) AS shops,
       (SELECT string_agg(k, ', ' ORDER BY k) FROM (SELECT business_type || ' ' || count(*) AS k FROM public.tenants GROUP BY business_type) x) AS by_type,
       (SELECT count(*) FROM public.tenants WHERE modules <> '{}'::jsonb) AS shops_with_own_switches,
       (SELECT md5(string_agg(id::text || modules::text, '' ORDER BY id)) FROM public.tenants) AS switches;
