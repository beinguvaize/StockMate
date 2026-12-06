-- Six functions still wrote their shop check as
--   x IS DISTINCT FROM current_tenant_id()
-- which is false when both sides are NULL (a signed-in account with no shop,
-- and an empty x). None of them is open today: three refuse an empty
-- p_tenant_id first, and three compare the sale's own shop, which is never
-- empty. They are brought to the same form as the other 42 (20270141) so that
-- one shape is used everywhere and the closing check of 20270141 needs no
-- exceptions:
--   x IS DISTINCT FROM current_tenant_id()  ->  NOT COALESCE(x = current_tenant_id(), false)
-- Signatures, SECURITY, owner, settings and grants are unchanged.
DO $all$
DECLARE
  v_strict boolean := true;
  r record;
  v_oid oid;
  v_def text;
  v_new text;
  v_patched int := 0;
  c_pat constant text := '([a-z_]+\.)?([a-z_]*tenant_id) IS DISTINCT FROM ((public\.)?current_tenant_id\(\))';
BEGIN
  FOR r IN SELECT * FROM (VALUES
    -- (signature, md5(pg_get_functiondef) before, md5(prosrc) after)
    ('_staff_advance_guard(uuid)', 'b222a231cbdbe8193260909bec158ec2', '0daab6d53054daba5c7c0e0a75dbea0f'),
    ('advance_order_status(uuid,text,uuid,text,text,text)', 'c2425e3f433931e32429e36cf77d1ff6', '3c1389423fa282131bc96840c8c8fe62'),
    ('bulk_add_products(uuid,text,jsonb)', '1d8118deae189e65b61702c07b67e924', '7c3da9e38d996eae6df3a283b83c5237'),
    ('dispatch_sale(text,uuid)', '0f22ffb1df1a30c451f183f9e734ca5b', '16b6b6576abaf6f27c837ba30ac60393'),
    ('unvoid_sale(text,numeric,uuid)', '2d5f73e2e5a17273c7d33084ab179a4d', 'c3ce56b33d37d9b3b9396802d8a9e982'),
    ('void_sale(text,text,uuid)', '16ffedeb99681ff84471419e71b04bd1', '602a689b035e06f8a66f4b167c63f7b8')
  ) AS t(sig, before_md5, after_md5) LOOP
    v_oid := to_regprocedure('public.' || r.sig);
    IF v_oid IS NULL OR md5(pg_get_functiondef(v_oid)) <> r.before_md5 THEN
      IF v_strict THEN
        RAISE EXCEPTION '% is missing or not the body this was written against; re-read it before applying', r.sig;
      END IF;
      RAISE NOTICE 'skipped (not the production body here): %', r.sig;
      CONTINUE;
    END IF;
    v_def := pg_get_functiondef(v_oid);
    IF (SELECT count(*) FROM regexp_matches(v_def, c_pat, 'g')) <> 1 THEN
      RAISE EXCEPTION '%: shop check not found exactly once', r.sig;
    END IF;
    v_new := regexp_replace(v_def, c_pat, 'NOT COALESCE(\1\2 = \3, false)');
    EXECUTE v_new;
    IF md5((SELECT prosrc FROM pg_proc WHERE oid = v_oid)) <> r.after_md5 THEN
      RAISE EXCEPTION '%: new body is not the one computed from production', r.sig;
    END IF;
    v_patched := v_patched + 1;
  END LOOP;
  IF v_strict AND v_patched <> 6 THEN RAISE EXCEPTION 'patched % shop checks, expected 6', v_patched; END IF;
END
$all$;

DO $post$
DECLARE v_bad text;
BEGIN
  -- no shop check of any open shape left anywhere in public
  SELECT string_agg(p.proname, ', ') INTO v_bad
    FROM (SELECT proname, regexp_replace(prosrc,
                   'COALESCE\(([a-z_]+\.)?[a-z_]*tenant_id = (public\.)?current_tenant_id\(\), false\)',
                   'SHOP_OK', 'g') AS prosrc
            FROM pg_proc WHERE pronamespace = 'public'::regnamespace) p
   WHERE p.prosrc ~ '(<>|!=)\s*(public\.)?current_tenant_id\(\)'
      OR p.prosrc ~ 'NOT\s*\([^\n]*[a-z_]tenant_id = (public\.)?current_tenant_id\(\)'
      OR p.prosrc ~ 'IS DISTINCT FROM\s*(public\.)?current_tenant_id\(\)';
  IF v_bad IS NOT NULL AND to_regprocedure('public.get_dashboard_kpis(uuid,text)') IS NOT NULL THEN
    RAISE EXCEPTION 'shop checks of an open shape remain in: %', v_bad;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
              AND p.proname IN ('advance_order_status', 'bulk_add_products', 'dispatch_sale', 'unvoid_sale', 'void_sale')
              AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE')) THEN
    RAISE EXCEPTION 'a signed-in function lost EXECUTE';
  END IF;
END
$post$;
