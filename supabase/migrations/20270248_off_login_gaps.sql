-- ==============================================================
-- 20270248: the last paths that did not ask whether a login is off
-- ==============================================================
-- LOCAL ONLY until it is on production.
--
-- 1. convert_sale_to_invoice and enqueue_irn_request are SECURITY DEFINER and
--    looked the shop up in users by id alone, so a switched-off or removed
--    login with a live session could still use them. The caller's own shop now
--    comes from current_tenant_id() (20270212: NULL for an off login), so such
--    a login is refused with the message a login without a shop already gets.
--    A platform admin acting for another user goes the old way; is_global_admin()
--    is false for an off admin, so that path was closed by 20270212.
--    Patched in place from the live definition: signature, volatility,
--    search_path, owner and grants stay, and no overload is made.
--
-- 2. users.status may only be ACTIVE or INACTIVE. 20270212 treats INACTIVE as
--    off and everything else as on, so a value like SUSPENDED read as "off" to
--    a person and worked as "on". NULL stays legal (it counts as on, as
--    before). A check, not a trigger, so restore needs no stand-aside; restore
--    never writes users.
--
-- Correction to the header of 20270216, point 3: it lists the dynamic-service
-- edge function among the places "already stricter than the off rule". That was
-- wrong. It checked status and deleted_at only for staff with Users edit, not
-- for an owner or a platform admin. dynamic-service now refuses an off or
-- removed caller of any role (supabase/functions/dynamic-service, deployed
-- separately; test: src/lib/dynamicServiceOffLogin.test.js).
--
-- Refuses, changing nothing, when 20270212 is missing, a function is not the
-- one expected, or a users row holds another status. Safe to run twice.
-- Expected bodies (md5 of prosrc):
--   convert_sale_to_invoice  2ce9b06d08628a2b8bb068f97f4d61d8  production, DEV
--   enqueue_irn_request      528cd08ecbcc35470259e4345c8a33ea  production
--                            6874cbb608437a0cb24cbdf386113261  the same with the
--                            plan lock line of 20270210 (DEV)
-- Undo: supabase/tests/off_login_gaps_undo.sql (exact).

SET lock_timeout = '10s';

DO $m$
DECLARE
  v_old constant text := E'  SELECT tenant_id INTO v_tenant_id FROM public.users WHERE id = p_user_id::text LIMIT 1;\n';
  v_new constant text :=
       E'  -- Own shop through the helper: NULL when the login is off or removed. /* off login (20270248) */\n'
    || E'  IF p_user_id IS NOT DISTINCT FROM auth.uid() THEN v_tenant_id := public.current_tenant_id();\n'
    || E'  ELSE SELECT tenant_id INTO v_tenant_id FROM public.users WHERE id = p_user_id::text LIMIT 1; END IF;\n';
  v_check constant text := $c$CHECK ((status = ANY (ARRAY['ACTIVE'::text, 'INACTIVE'::text])))$c$;
  f      record;
  r      record;
  a      record;
  v_def  text;
  v_n    int;
  v_have text;
BEGIN
  FOR f IN SELECT unnest(ARRAY['current_tenant_id', 'is_global_admin']) AS name LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace
                    AND p.proname = f.name AND position('off login (20270212)' in p.prosrc) > 0) THEN
      RAISE EXCEPTION '20270248: apply 20270212 first (% does not check the login); not changed', f.name;
    END IF;
  END LOOP;

  FOR f IN SELECT * FROM (VALUES
      ('convert_sale_to_invoice', ARRAY['2ce9b06d08628a2b8bb068f97f4d61d8']),
      ('enqueue_irn_request',     ARRAY['528cd08ecbcc35470259e4345c8a33ea', '6874cbb608437a0cb24cbdf386113261'])
    ) AS x(name, bodies)
  LOOP
    SELECT count(*) INTO v_n FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = f.name;
    IF v_n <> 1 THEN RAISE EXCEPTION '20270248: % versions of %, expected 1; not changed', v_n, f.name; END IF;
    SELECT p.oid, p.prosrc, p.provolatile, p.prosecdef, p.proconfig, p.proacl, p.proowner INTO r
      FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = f.name;
    CONTINUE WHEN position('off login (20270248)' in r.prosrc) > 0;   -- already patched
    IF NOT (md5(r.prosrc) = ANY (f.bodies)) THEN
      RAISE EXCEPTION '20270248: % is not the version expected (md5 %); not changed', f.name, md5(r.prosrc);
    END IF;
    IF (length(r.prosrc) - length(replace(r.prosrc, v_old, ''))) / length(v_old) <> 1 THEN
      RAISE EXCEPTION '20270248: shop lookup of % not found exactly once; not changed', f.name;
    END IF;
    v_def := pg_get_functiondef(r.oid);
    IF (length(v_def) - length(replace(v_def, r.prosrc, ''))) / length(r.prosrc) <> 1 THEN
      RAISE EXCEPTION '20270248: body of % not found exactly once in its definition; not changed', f.name;
    END IF;
    EXECUTE replace(v_def, r.prosrc, replace(r.prosrc, v_old, v_new));
    SELECT p.oid, p.provolatile, p.prosecdef, p.proconfig, p.proacl, p.proowner INTO a
      FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = f.name;
    IF (a.oid, a.provolatile, a.prosecdef, a.proconfig, a.proacl::text, a.proowner)
       IS DISTINCT FROM (r.oid, r.provolatile, r.prosecdef, r.proconfig, r.proacl::text, r.proowner) THEN
      RAISE EXCEPTION '20270248: settings or grants of % moved; not changed', f.name;
    END IF;
  END LOOP;

  SELECT pg_get_constraintdef(c.oid) INTO v_have FROM pg_constraint c
   WHERE c.conrelid = 'public.users'::regclass AND c.conname = 'users_status_allowed';
  IF v_have IS NULL THEN
    SELECT count(*) INTO v_n FROM public.users WHERE status NOT IN ('ACTIVE', 'INACTIVE');
    IF v_n > 0 THEN RAISE EXCEPTION '20270248: % users rows hold another status; not changed', v_n; END IF;
    ALTER TABLE public.users ADD CONSTRAINT users_status_allowed CHECK (status IN ('ACTIVE', 'INACTIVE'));
  ELSIF v_have <> v_check THEN
    RAISE EXCEPTION '20270248: users_status_allowed exists with another rule (%); not changed', v_have;
  END IF;
END $m$;
