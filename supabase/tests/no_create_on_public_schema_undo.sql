-- UNDO 20270243 (exact reverse: gives CREATE back only to those that held it)
DO $undo$
DECLARE r record;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF to_regclass('public._schema_acl_20270243') IS NULL THEN
    RAISE EXCEPTION '20270243 is not applied';
  END IF;
  FOR r IN SELECT * FROM public._schema_acl_20270243 ORDER BY grantee LOOP
    EXECUTE format('GRANT CREATE ON SCHEMA public TO %s%s',
      CASE WHEN r.grantee = 'PUBLIC' THEN 'PUBLIC' ELSE r.grantee::regrole::text END,
      CASE WHEN r.grantable THEN ' WITH GRANT OPTION' ELSE '' END);
  END LOOP;
  DROP TABLE public._schema_acl_20270243;
END $undo$;
