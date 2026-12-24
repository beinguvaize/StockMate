-- ==============================================================
-- 20270243 no_create_on_public_schema (PRIVATE: not on main)
-- ==============================================================
-- The API roles (anon, authenticated) and PUBLIC lose CREATE on schema
-- public. Hardening: nothing a login can reach runs DDL today, but almost
-- every SECURITY DEFINER function here has search_path = public, so whoever
-- could create an object in public could put code in front of them.
-- USAGE, every table and function grant, and the owner's rights stay as they
-- are. Nothing needs the right: DEV has never had it; migrations and the cron
-- jobs run as postgres, edge functions use the API (no DDL), and the vendor's
-- roles own their own schemas.
-- service_role is not named. If its CREATE came only from PUBLIC it goes too
-- (as on DEV); a grant of its own stays.
--
-- What was held is kept in public._schema_acl_20270243 (closed to the API
-- roles), so the undo gives back exactly that, no more.
-- Undo: supabase/tests/no_create_on_public_schema_undo.sql

DO $mig$
DECLARE left_over text;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF to_regclass('public._schema_acl_20270243') IS NOT NULL THEN
    RAISE EXCEPTION '20270243: already applied';
  END IF;

  CREATE TABLE public._schema_acl_20270243 (grantee text PRIMARY KEY, grantable boolean NOT NULL, acl_before text);
  ALTER TABLE public._schema_acl_20270243 ENABLE ROW LEVEL SECURITY;
  REVOKE ALL ON public._schema_acl_20270243 FROM PUBLIC, anon, authenticated, service_role;
  INSERT INTO public._schema_acl_20270243
  SELECT g, bool_or(a.is_grantable), max(n.nspacl::text)
    FROM pg_namespace n
    CROSS JOIN LATERAL aclexplode(COALESCE(n.nspacl, acldefault('n', n.nspowner))) a
    CROSS JOIN LATERAL (SELECT CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE a.grantee::regrole::text END) x(g)
   WHERE n.nspname = 'public' AND a.privilege_type = 'CREATE' AND g IN ('PUBLIC', 'anon', 'authenticated')
   GROUP BY g;

  REVOKE CREATE ON SCHEMA public FROM PUBLIC, anon, authenticated;

  -- a grant made by another role is not touched by the REVOKE above (it only
  -- warns), so look at the result
  SELECT string_agg(r, ', ') INTO left_over FROM unnest(ARRAY['anon', 'authenticated']) r
   WHERE has_schema_privilege(r, 'public', 'CREATE');
  IF left_over IS NOT NULL OR EXISTS (SELECT 1 FROM pg_namespace n, aclexplode(n.nspacl) a
                                       WHERE n.nspname = 'public' AND a.grantee = 0 AND a.privilege_type = 'CREATE') THEN
    RAISE EXCEPTION '20270243: CREATE on schema public is still held by % (granted by another role, or through a role membership); nothing changed',
      COALESCE(left_over, 'PUBLIC');
  END IF;
  IF NOT has_schema_privilege('postgres', 'public', 'CREATE') THEN
    RAISE EXCEPTION '20270243: postgres would lose CREATE on schema public (migrations need it); nothing changed';
  END IF;
  IF NOT (has_schema_privilege('anon', 'public', 'USAGE') AND has_schema_privilege('authenticated', 'public', 'USAGE')
          AND has_schema_privilege('service_role', 'public', 'USAGE')) THEN
    RAISE EXCEPTION '20270243: an API role has no USAGE on schema public; nothing changed';
  END IF;
END $mig$;
