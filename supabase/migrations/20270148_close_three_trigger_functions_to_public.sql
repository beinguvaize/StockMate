-- Three trigger functions still granted EXECUTE to PUBLIC and anon on
-- production. They are trigger functions (they fire from their triggers
-- whatever the caller's grants, and cannot be called directly), so this
-- changes no behaviour: it brings production's grants in line with dev.
DO $pre$
DECLARE r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('_trg_payments_recalc_outstanding()', '3985fab518841e824fcf2df00b56d4d2'),
    ('gl_post_client_payments()', '42c8062cc11058fa22f1fc5c9b341738'),
    ('post_sale_to_ledger()', '2acd0a87be6f2736d30238f4ff0708ca')
  ) AS t(sig, src_md5) LOOP
    IF to_regprocedure('public.' || r.sig) IS NULL
       OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.' || r.sig)) <> r.src_md5
       OR (SELECT prorettype FROM pg_proc WHERE oid = to_regprocedure('public.' || r.sig)) <> 'trigger'::regtype THEN
      RAISE EXCEPTION '% is missing, changed, or not a trigger function; re-read it before applying', r.sig;
    END IF;
  END LOOP;
END
$pre$;

REVOKE ALL ON FUNCTION public._trg_payments_recalc_outstanding() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.gl_post_client_payments() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.post_sale_to_ledger() FROM PUBLIC, anon;

DO $post$
DECLARE r record;
BEGIN
  FOR r IN SELECT p.oid, p.oid::regprocedure::text AS sig, p.proacl FROM pg_proc p
            WHERE p.pronamespace = 'public'::regnamespace
              AND p.proname IN ('_trg_payments_recalc_outstanding', 'gl_post_client_payments', 'post_sale_to_ledger') LOOP
    IF has_function_privilege('anon', r.oid, 'EXECUTE')
       OR EXISTS (SELECT 1 FROM aclexplode(r.proacl) a WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE')
       OR NOT has_function_privilege('authenticated', r.oid, 'EXECUTE')
       OR NOT has_function_privilege('service_role', r.oid, 'EXECUTE') THEN
      RAISE EXCEPTION '% grants are wrong after the change', r.sig;
    END IF;
  END LOOP;
  IF (SELECT count(*) FROM pg_trigger WHERE NOT tgisinternal AND tgenabled <> 'D'
        AND tgname IN ('trg_payments_outstanding', 'trg_gl_client_payments', 'trg_sales_post_ledger')) <> 3 THEN
    RAISE EXCEPTION 'one of the three triggers is missing or disabled';
  END IF;
END
$post$;
