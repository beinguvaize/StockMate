-- Undo of 20270247: takes the "login is on" condition out of the own-row
-- clause of users.tenant_select again. Does nothing where it is not there.
SET lock_timeout = '10s';

DO $u$
DECLARE
  own constant text := '(id = (( SELECT auth.uid() AS uid))::text)';
  on_rule constant text := $r$ AND (deleted_at IS NULL) AND (upper(regexp_replace(COALESCE(status, ''::text), '\s'::text, ''::text, 'g'::text)) <> 'INACTIVE'::text)$r$;
  v_qual text;
BEGIN
  SELECT qual INTO v_qual FROM pg_policies
   WHERE schemaname = 'public' AND tablename = 'users' AND policyname = 'tenant_select';
  IF v_qual IS NULL THEN RAISE EXCEPTION 'undo 20270247: users.tenant_select not found'; END IF;
  IF position('INACTIVE' in v_qual) = 0 THEN RAISE NOTICE 'undo 20270247: nothing to undo'; RETURN; END IF;
  IF position('(' || own || on_rule || ')' in v_qual) = 0 THEN
    RAISE EXCEPTION 'undo 20270247: condition not recognised in %; not changed', v_qual;
  END IF;
  EXECUTE 'ALTER POLICY tenant_select ON public.users USING (' || replace(v_qual, '(' || own || on_rule || ')', own) || ')';
END $u$;
