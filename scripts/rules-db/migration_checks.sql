-- After the pending migrations: what must not have changed did not.
DO $c$
DECLARE
  b record; n int; v_acl text[]; v_secdef boolean; v_cfg text[]; v_owner text;
BEGIN
  FOR b IN SELECT * FROM harness.fn_before LOOP
    SELECT count(*) INTO n FROM pg_proc WHERE proname = b.proname AND pronamespace = 'public'::regnamespace;
    IF n <> 1 THEN RAISE EXCEPTION 'check: % has % signatures', b.proname, n; END IF;
    SELECT p.prosecdef, p.proconfig, pg_get_userbyid(p.proowner),
           ARRAY(SELECT format('%s:%s:%s', CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END,
                               a.privilege_type, a.is_grantable)
                   FROM aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a ORDER BY 1)
      INTO v_secdef, v_cfg, v_owner, v_acl
      FROM pg_proc p WHERE p.proname = b.proname AND p.pronamespace = 'public'::regnamespace;
    IF v_secdef IS DISTINCT FROM b.prosecdef THEN RAISE EXCEPTION 'check: % SECURITY changed', b.proname; END IF;
    IF v_cfg IS DISTINCT FROM b.proconfig THEN RAISE EXCEPTION 'check: % settings changed: % -> %', b.proname, b.proconfig, v_cfg; END IF;
    IF v_owner IS DISTINCT FROM b.owner THEN RAISE EXCEPTION 'check: % owner changed', b.proname; END IF;
    IF v_acl IS DISTINCT FROM b.acl THEN RAISE EXCEPTION 'check: % grants changed: % -> %', b.proname, b.acl, v_acl; END IF;
  END LOOP;
  IF (SELECT count(*) FROM harness.fn_before) <> 16 THEN RAISE EXCEPTION 'check: expected 16 functions captured before'; END IF;
  -- the captured md5s (or, for a body applied-migrations.txt replaced, the
  -- md5 recorded in applied_md5.sql) are what pg_get_functiondef gives here
  -- too, so the migrations' "is this still the live body" assertion is meaningful
  IF EXISTS (SELECT 1 FROM harness.fn_before WHERE md5 NOT IN
             (SELECT md5 FROM harness.manifest_md5
              UNION ALL SELECT md5 FROM harness.applied_md5 a WHERE a.proname = fn_before.proname)) THEN
    RAISE EXCEPTION 'check: a local definition does not hash to its captured md5';
  END IF;
  -- an internal helper added by a pending migration must not be callable by app roles
  IF EXISTS (SELECT 1 FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
              WHERE p.proname IN ('purchase_paid_at_counter', 'ledger_account_provision') AND p.pronamespace = 'public'::regnamespace
                AND (a.grantee = 0 OR pg_get_userbyid(a.grantee) IN ('anon', 'authenticated', 'service_role'))) THEN
    RAISE EXCEPTION 'check: an internal helper is executable by PUBLIC or an app role';
  END IF;
  -- 20270113: void/unvoid no longer executable by PUBLIC or anon; signed-in users keep it
  IF has_function_privilege('anon', 'public.void_sale(text,text,uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.unvoid_sale(text,numeric,uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.void_sale(text,text,uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.unvoid_sale(text,numeric,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'check: void_sale/unvoid_sale grants are not anon-off, authenticated-on';
  END IF;
  -- 20270161: the four stay closed to PUBLIC and anon, open to signed-in users
  IF has_function_privilege('anon', 'public.void_sale(text,text,uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.unvoid_sale(text,numeric,uuid)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date)', 'EXECUTE')
     OR has_function_privilege('anon', 'public.reverse_sales_return(text,uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.reverse_sales_return(text,uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'check: void/unvoid/return grants are not anon-off, authenticated-on';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_purchases_post_ledger'
                  AND tgfoid = 'public.post_purchase_to_ledger()'::regprocedure) THEN
    RAISE EXCEPTION 'check: trg_purchases_post_ledger no longer calls post_purchase_to_ledger';
  END IF;
  IF pg_get_function_arguments('public.settle_sale_payment'::regproc) NOT LIKE '%, p_op_id text DEFAULT NULL::text'
     OR pg_get_function_arguments('public.adjust_inventory_atomic'::regproc) NOT LIKE '%, p_op_id text DEFAULT NULL::text' THEN
    RAISE EXCEPTION 'check: p_op_id is not the last, optional parameter';
  END IF;
END
$c$;
SELECT 'migration checks passed: one signature each, same SECURITY/search_path/owner/grants, captured/applied md5s matched before applying';
