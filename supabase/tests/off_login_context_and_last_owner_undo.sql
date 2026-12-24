-- Undo for 20270213_off_login_context_and_last_owner.sql (exact).
SET lock_timeout = '10s';
DROP TRIGGER IF EXISTS trg_users_last_owner_guard ON public.users;
DROP FUNCTION IF EXISTS public._users_last_owner_guard();
DO $undo$
DECLARE r record; v_new text;
BEGIN
  SELECT p.oid, p.prosrc INTO r FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'get_my_tenant_context'
     AND position('off login (20270213)' in p.prosrc) > 0;
  IF NOT FOUND THEN RETURN; END IF;
  v_new := replace(r.prosrc,
    ' and u.deleted_at is null and upper(regexp_replace(coalesce(u.status, ''''), ''\s'', '''', ''g'')) <> ''INACTIVE'' /* off login (20270213) */', '');
  IF position('off login (20270213)' in v_new) > 0 THEN RAISE EXCEPTION 'undo: get_my_tenant_context not restored'; END IF;
  EXECUTE replace(pg_get_functiondef(r.oid), r.prosrc, v_new);
END $undo$;
