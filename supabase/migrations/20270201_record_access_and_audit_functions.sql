-- ============================================================================
-- Record the access, audit and error-log functions as production runs them
-- ============================================================================
--
-- History, not a change. These functions run on production but no migration
-- in this repo creates them (they were applied straight to the database).
-- This file re-creates each exactly as production has it, in the style of
-- 20270197_record_convert_sale_to_invoice. Functions only: the tables,
-- views and triggers they use are not created here (see the PR).
--
-- Needs (not in any migration): tables users, audit_log. rls_auto_enable
-- is an event-trigger function; production has NO event trigger using it
-- (DEV has one, ensure_rls on ddl_command_end).
-- Recorded as is, including two production facts worth a look:
-- can_write_inventory is executable by PUBLIC and anon, and
-- create_staff_account is SECURITY DEFINER with no search_path setting.
--
-- Production on 14 Dec 2026 (read from its catalog, pg_get_functiondef):
--   public.can_write_inventory(text)
--     prosrc md5 e05c2d414ecec055c3c813f675a0b4e6; sql; STABLE; SECURITY DEFINER; settings {search_path=public}; owner postgres
--     proacl {=X/postgres,anon=X/postgres,authenticated=X/postgres,postgres=X/postgres,service_role=X/postgres}
--   public.is_admin()
--     prosrc md5 1f20904e3b3487a4b2472d58032e6979; sql; VOLATILE; SECURITY DEFINER; settings {"search_path=public, auth"}; owner postgres
--     proacl {authenticated=X/postgres,postgres=X/postgres,service_role=X/postgres}
--   public.is_admin_check()
--     prosrc md5 951e8cc98cda6b7ce49cd009706d22ca; sql; VOLATILE; SECURITY DEFINER; settings {"search_path=public, auth"}; owner postgres
--     proacl {authenticated=X/postgres,postgres=X/postgres,service_role=X/postgres}
--   public.log_audit_event(text,text,text,text,jsonb)
--     prosrc md5 7c9ab2492ff763d90d860e6789647ea9; plpgsql; VOLATILE; SECURITY DEFINER; settings {"search_path=public, auth"}; owner postgres
--     proacl {authenticated=X/postgres,postgres=X/postgres,service_role=X/postgres}
--   public.record_platform_error(uuid,uuid,text,text,text,text,text,text,text,text)
--     prosrc md5 808170fb97101d96121ba43f89a8b079; plpgsql; VOLATILE; SECURITY DEFINER; settings none; owner postgres
--     proacl {authenticated=X/postgres,postgres=X/postgres,service_role=X/postgres}
--   public.rls_auto_enable()
--     prosrc md5 99be20677b456ea8d3be47bdd44fb369; plpgsql; VOLATILE; SECURITY DEFINER; settings {search_path=pg_catalog}; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--   public.create_staff_account(text,text,text[],text,uuid)
--     prosrc md5 4549b3c50d605f9104fd668b4cca422e; plpgsql; VOLATILE; SECURITY DEFINER; settings none; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--
-- Safe on production: it refuses (and changes nothing) unless every live
-- body is byte-for-byte the one recorded here and is the only signature of
-- its name; when it is, CREATE OR REPLACE writes the same body, settings and
-- grants, so nothing changes in effect. On a database that lacks one of
-- them it creates it (as 20270197). Checked after: body md5, volatility,
-- SECURITY DEFINER, settings, owner, language, grants, one signature each.
-- ============================================================================

DO $guard$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('can_write_inventory', 'public.can_write_inventory(text)', 'e05c2d414ecec055c3c813f675a0b4e6'),
    ('is_admin', 'public.is_admin()', '1f20904e3b3487a4b2472d58032e6979'),
    ('is_admin_check', 'public.is_admin_check()', '951e8cc98cda6b7ce49cd009706d22ca'),
    ('log_audit_event', 'public.log_audit_event(text,text,text,text,jsonb)', '7c9ab2492ff763d90d860e6789647ea9'),
    ('record_platform_error', 'public.record_platform_error(uuid,uuid,text,text,text,text,text,text,text,text)', '808170fb97101d96121ba43f89a8b079'),
    ('rls_auto_enable', 'public.rls_auto_enable()', '99be20677b456ea8d3be47bdd44fb369'),
    ('create_staff_account', 'public.create_staff_account(text,text,text[],text,uuid)', '4549b3c50d605f9104fd668b4cca422e')
  ) AS x(fn, sig, md5) LOOP
    IF (SELECT count(*) FROM pg_proc WHERE proname = r.fn AND pronamespace = 'public'::regnamespace) > 1 THEN
      RAISE EXCEPTION '% has more than one signature: resolve that first, nothing changed', r.fn;
    END IF;
    IF (SELECT count(*) FROM pg_proc WHERE proname = r.fn AND pronamespace = 'public'::regnamespace) = 1
       AND to_regprocedure(r.sig) IS NULL THEN
      RAISE EXCEPTION '% exists with a different signature: not the recorded one, nothing changed', r.fn;
    END IF;
    IF to_regprocedure(r.sig) IS NOT NULL
       AND (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.sig)) <> r.md5 THEN
      RAISE EXCEPTION '% differs from the body recorded on 14 Dec 2026 (md5 %); re-record it, nothing changed',
        r.fn, (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure(r.sig));
    END IF;
  END LOOP;
END $guard$;

CREATE OR REPLACE FUNCTION public.can_write_inventory(p_action text)
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT COALESCE((
    SELECT CASE
      WHEN u.roles @> ARRAY['GLOBAL_ADMIN']::text[] THEN true
      WHEN u.roles @> ARRAY['OWNER']::text[]        THEN true
      WHEN u.roles @> ARRAY['STAFF']::text[]        THEN false
      WHEN u.roles @> ARRAY['SALES']::text[]        THEN false
      WHEN u.roles @> ARRAY['INVENTORY']::text[]    THEN true
      WHEN u.roles @> ARRAY['DRIVER']::text[]       THEN false
      ELSE COALESCE((u.permissions -> 'inventory' ->> p_action)::boolean, false)
    END
      FROM public.users u
     WHERE u.id = (auth.uid())::text
  ), false);
$function$;

ALTER FUNCTION public.can_write_inventory(text) OWNER TO postgres;
GRANT EXECUTE ON FUNCTION public.can_write_inventory(text) TO PUBLIC, anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.is_admin()
 RETURNS boolean
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth'
AS $function$
  -- Using a direct check to avoid recursion on the users table
  -- Note: SELECTing from public.users as SECURITY DEFINER bypasses RLS
  SELECT EXISTS (
    SELECT 1 FROM public.users 
    WHERE public.users.id = (auth.uid())::text 
    AND (public.users.roles @> '{OWNER}' OR public.users.roles @> '{GLOBAL_ADMIN}')
  );
$function$;

ALTER FUNCTION public.is_admin() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.is_admin() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_admin() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.is_admin_check()
 RETURNS boolean
 LANGUAGE sql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth'
AS $function$
  SELECT public.is_admin();
$function$;

ALTER FUNCTION public.is_admin_check() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.is_admin_check() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_admin_check() TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.log_audit_event(p_action text, p_entity_type text, p_entity_id text, p_summary text, p_metadata jsonb DEFAULT '{}'::jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth'
AS $function$
declare
  v_tenant uuid;
  v_email  text;
begin
  v_tenant := current_tenant_id();
  if v_tenant is null then
    -- Don't silently drop; callers should be tenant-scoped.
    raise exception 'audit_log: no tenant in session';
  end if;

  select email into v_email from auth.users where id = auth.uid();

  insert into public.audit_log
    (tenant_id, actor_id, actor_email, action, entity_type, entity_id, summary, metadata)
  values
    (v_tenant, auth.uid(), v_email, p_action, p_entity_type, p_entity_id, p_summary, coalesce(p_metadata, '{}'::jsonb));
end;
$function$;

ALTER FUNCTION public.log_audit_event(text,text,text,text,jsonb) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.log_audit_event(text,text,text,text,jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.log_audit_event(text,text,text,text,jsonb) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.record_platform_error(p_tenant_id uuid, p_user_id uuid, p_user_role text, p_module text, p_action text, p_error_code text, p_error_message text, p_stack_trace text, p_severity text, p_plan_tier text)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
    v_error_id UUID;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;

    INSERT INTO public.platform_error_logs (
        tenant_id, user_id, user_role, module, action, 
        error_code, error_message, stack_trace, severity, plan_tier
    )
    VALUES (
        p_tenant_id, p_user_id, p_user_role, p_module, p_action, 
        p_error_code, p_error_message, p_stack_trace, p_severity, p_plan_tier
    )
    RETURNING id INTO v_error_id;
    
    RETURN v_error_id;
END;
$function$;

ALTER FUNCTION public.record_platform_error(uuid,uuid,text,text,text,text,text,text,text,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.record_platform_error(uuid,uuid,text,text,text,text,text,text,text,text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_platform_error(uuid,uuid,text,text,text,text,text,text,text,text) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.rls_auto_enable()
 RETURNS event_trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'pg_catalog'
AS $function$
DECLARE
  cmd record;
BEGIN
  FOR cmd IN
    SELECT *
    FROM pg_event_trigger_ddl_commands()
    WHERE command_tag IN ('CREATE TABLE', 'CREATE TABLE AS', 'SELECT INTO')
      AND object_type IN ('table','partitioned table')
  LOOP
     IF cmd.schema_name IS NOT NULL AND cmd.schema_name IN ('public') AND cmd.schema_name NOT IN ('pg_catalog','information_schema') AND cmd.schema_name NOT LIKE 'pg_toast%' AND cmd.schema_name NOT LIKE 'pg_temp%' THEN
      BEGIN
        EXECUTE format('alter table if exists %s enable row level security', cmd.object_identity);
        RAISE LOG 'rls_auto_enable: enabled RLS on %', cmd.object_identity;
      EXCEPTION
        WHEN OTHERS THEN
          RAISE LOG 'rls_auto_enable: failed to enable RLS on %', cmd.object_identity;
      END;
     ELSE
        RAISE LOG 'rls_auto_enable: skip % (either system schema or not in enforced list: %.)', cmd.object_identity, cmd.schema_name;
     END IF;
  END LOOP;
END;
$function$;

ALTER FUNCTION public.rls_auto_enable() OWNER TO postgres;
REVOKE ALL ON FUNCTION public.rls_auto_enable() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rls_auto_enable() TO service_role;

CREATE OR REPLACE FUNCTION public.create_staff_account(p_email text, p_password text, p_roles text[], p_name text, p_tenant_id uuid)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  new_userId UUID;
BEGIN
  -- Insert into auth.users (Standard Supabase Auth)
  -- Note: We include tenant_id in user_metadata for easy access via JWT
  INSERT INTO auth.users (
    instance_id, id, aud, role, email,
    encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data,
    created_at, updated_at,
    confirmation_token, is_super_admin
  )
  VALUES (
    '00000000-0000-0000-0000-000000000000',
    gen_random_uuid(),
    'authenticated', 'authenticated',
    p_email,
    crypt(p_password, gen_salt('bf')),
    now(),
    '{"provider":"email","providers":["email"]}',
    jsonb_build_object('name', p_name, 'roles', p_roles, 'tenant_id', p_tenant_id),
    now(), now(), '', false
  )
  RETURNING id INTO new_userId;

  -- Insert into public.users with the correct tenant_id
  INSERT INTO public.users (id, email, name, roles, status, tenant_id)
  VALUES (new_userId, p_email, p_name, p_roles, 'ACTIVE', p_tenant_id)
  ON CONFLICT (id) DO UPDATE 
  SET roles = p_roles, 
      tenant_id = EXCLUDED.tenant_id,
      name = EXCLUDED.name;

  RETURN new_userId;
END;
$function$;

ALTER FUNCTION public.create_staff_account(text,text,text[],text,uuid) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.create_staff_account(text,text,text[],text,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.create_staff_account(text,text,text[],text,uuid) TO service_role;

DO $check$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('can_write_inventory', 'public.can_write_inventory(text)', 'e05c2d414ecec055c3c813f675a0b4e6', 's|true|{search_path=public}|postgres|sql', ARRAY['=X/postgres', 'anon=X/postgres', 'authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres']),
    ('is_admin', 'public.is_admin()', '1f20904e3b3487a4b2472d58032e6979', 'v|true|{"search_path=public, auth"}|postgres|sql', ARRAY['authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres']),
    ('is_admin_check', 'public.is_admin_check()', '951e8cc98cda6b7ce49cd009706d22ca', 'v|true|{"search_path=public, auth"}|postgres|sql', ARRAY['authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres']),
    ('log_audit_event', 'public.log_audit_event(text,text,text,text,jsonb)', '7c9ab2492ff763d90d860e6789647ea9', 'v|true|{"search_path=public, auth"}|postgres|plpgsql', ARRAY['authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres']),
    ('record_platform_error', 'public.record_platform_error(uuid,uuid,text,text,text,text,text,text,text,text)', '808170fb97101d96121ba43f89a8b079', 'v|true||postgres|plpgsql', ARRAY['authenticated=X/postgres', 'postgres=X/postgres', 'service_role=X/postgres']),
    ('rls_auto_enable', 'public.rls_auto_enable()', '99be20677b456ea8d3be47bdd44fb369', 'v|true|{search_path=pg_catalog}|postgres|plpgsql', ARRAY['postgres=X/postgres', 'service_role=X/postgres']),
    ('create_staff_account', 'public.create_staff_account(text,text,text[],text,uuid)', '4549b3c50d605f9104fd668b4cca422e', 'v|true||postgres|plpgsql', ARRAY['postgres=X/postgres', 'service_role=X/postgres'])
  ) AS x(fn, sig, md5, settings, acl) LOOP
    IF (SELECT count(*) FROM pg_proc WHERE proname = r.fn AND pronamespace = 'public'::regnamespace) <> 1 THEN
      RAISE EXCEPTION '%: not exactly one signature', r.fn;
    END IF;
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = r.sig::regprocedure) <> r.md5 THEN
      RAISE EXCEPTION '%: recorded body does not reproduce production''s (md5 %)',
        r.fn, (SELECT md5(prosrc) FROM pg_proc WHERE oid = r.sig::regprocedure);
    END IF;
    IF (SELECT provolatile::text || '|' || prosecdef::text || '|' || COALESCE(proconfig::text, '') || '|'
               || pg_get_userbyid(proowner)::text || '|' || (SELECT lanname::text FROM pg_language WHERE oid = prolang)
          FROM pg_proc WHERE oid = r.sig::regprocedure) IS DISTINCT FROM r.settings THEN
      RAISE EXCEPTION '%: volatility, SECURITY DEFINER, settings, owner or language differ', r.fn;
    END IF;
    IF (SELECT array_agg(x::text ORDER BY x::text) FROM pg_proc p, unnest(p.proacl) x WHERE p.oid = r.sig::regprocedure)
       IS DISTINCT FROM r.acl THEN
      RAISE EXCEPTION '%: grants differ from production''s', r.fn;
    END IF;
  END LOOP;
END $check$;

NOTIFY pgrst, 'reload schema';
