-- UNDO 20270244 (exact reverse: gives back only what each table and the
-- default privileges had; a table dropped since is skipped, with a notice)
DO $undo$
DECLARE r record; v_to text; v_opt text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF to_regclass('public._table_acl_20270244') IS NULL THEN
    RAISE EXCEPTION '20270244 is not applied';
  END IF;
  FOR r IN SELECT s.kind, s.name, a.grantee, a.is_grantable, string_agg(a.privilege_type, ', ') AS privs
             FROM public._table_acl_20270244 s, aclexplode(s.acl_before::aclitem[]) a
            WHERE a.grantee IN (0, 'anon'::regrole, 'authenticated'::regrole)
              AND a.privilege_type IN ('TRUNCATE', 'REFERENCES', 'TRIGGER', 'MAINTAIN')
            GROUP BY s.kind, s.name, a.grantee, a.is_grantable ORDER BY s.kind, s.name, a.grantee LOOP
    v_to  := CASE WHEN r.grantee = 0 THEN 'PUBLIC' ELSE r.grantee::regrole::text END;
    v_opt := CASE WHEN r.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END;
    IF r.kind = 'default' THEN
      EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT %s ON TABLES TO %s%s', r.privs, v_to, v_opt);
    ELSIF to_regclass(format('public.%I', r.name)) IS NULL THEN
      RAISE NOTICE '20270244 undo: public.% is gone, skipped', r.name;
    ELSE
      EXECUTE format('GRANT %s ON public.%I TO %s%s', r.privs, r.name, v_to, v_opt);
    END IF;
  END LOOP;
  DROP TABLE public._table_acl_20270244;
END $undo$;
