-- ==============================================================
-- Shop preferences follow the Settings permission, on every plan
-- ==============================================================
-- Three shop-wide preferences live in public.settings (key/value):
--   text_style       proper | upper | as_typed          (web + phone, live)
--   sync_mode        ten_minutes | hour | manual | live  (phone)
--   send_bills_mode  at_once | ten_minutes | hour | end_of_day (phone)
--
-- Before: a client write to settings had to pass the RESTRICTIVE plan gate
-- has_module_access('settings'), which only ENTERPRISE satisfies, and no role
-- rule beyond the permissive tenant policies. So on Free/Growth/Pro even the
-- owner was refused, and on Enterprise the role rule was whatever the
-- permissive policies said.
--
-- After, for THESE THREE KEYS ONLY:
--   * public.set_shop_setting(p_tenant_id, p_key, p_value) is the one way in.
--     It allows the shop's owner, a login whose role has Settings edit
--     (can_edit_settings(), below), or a global admin, on any plan; everyone
--     else gets SHOP_SETTING_FORBIDDEN. No plan check.
--   * A direct INSERT / UPDATE / DELETE of one of these keys by a client
--     (current_user authenticated or anon, i.e. PostgREST) is refused by a
--     BEFORE trigger. Server code (SECURITY DEFINER functions such as
--     set_shop_setting and the shop restore, service_role) is not a client
--     and passes; a restore also passes explicitly through is_restoring().
--
-- Every OTHER key: the trigger returns the row untouched without looking at
-- anything else, and no policy, grant or function used by them is changed,
-- so their behaviour is exactly as before. Reads are unchanged.
--
-- Storage shape: value is jsonb; the web has always upserted the plain string
-- ('proper'), stored as the jsonb string "proper", which web and phone read
-- back as a string. set_shop_setting writes to_jsonb(p_value): the same shape.
-- ==============================================================

-- --------------------------------------------------------------
-- Who may edit Settings: mirrors the web's hasPermission('settings','edit')
-- (src/context/AuthContext.jsx), first match wins:
--   GLOBAL_ADMIN yes, OWNER yes, STAFF no (edit only on sales/clients/daybook),
--   SALES no, INVENTORY no, DRIVER no, anyone else (CUSTOM) by
--   permissions.settings.edit. Like can_manage_users(), the permission path
--   also needs an active, not-removed login. Read from public.users, never
--   from user_metadata. STABLE SECURITY DEFINER, pinned search_path, the same
--   shape as can_write_daybook() / can_manage_users().
-- --------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.can_edit_settings()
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
      WHEN u.roles @> ARRAY['INVENTORY']::text[]    THEN false
      WHEN u.roles @> ARRAY['DRIVER']::text[]       THEN false
      ELSE u.deleted_at IS NULL
           AND coalesce(u.status, 'ACTIVE') = 'ACTIVE'
           -- '= true' rather than ::boolean: a malformed value is a "no".
           AND COALESCE((u.permissions -> 'settings' ->> 'edit') = 'true', false)
    END
      FROM public.users u
     WHERE u.id = (auth.uid())::text
  ), false);
$function$;

REVOKE ALL ON FUNCTION public.can_edit_settings() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.can_edit_settings() TO authenticated, service_role;

COMMENT ON FUNCTION public.can_edit_settings() IS
  'Mirrors web hasPermission(''settings'',''edit''): global admin, owner, or a CUSTOM login (active) with permissions.settings.edit.';

-- --------------------------------------------------------------
-- The one way to change a shop preference.
-- --------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.set_shop_setting(p_tenant_id uuid, p_key text, p_value text)
 RETURNS jsonb
 LANGUAGE plpgsql
 VOLATILE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_allowed text[];
BEGIN
  v_allowed := CASE p_key
    WHEN 'text_style'      THEN ARRAY['proper','upper','as_typed']
    WHEN 'sync_mode'       THEN ARRAY['ten_minutes','hour','manual','live']
    WHEN 'send_bills_mode' THEN ARRAY['at_once','ten_minutes','hour','end_of_day']
  END;
  IF v_allowed IS NULL THEN
    RAISE EXCEPTION 'SHOP_SETTING_UNKNOWN_KEY: "%" is not a shop setting that can be changed here.', coalesce(p_key, '')
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF p_value IS NULL OR NOT (p_value = ANY (v_allowed)) THEN
    RAISE EXCEPTION 'SHOP_SETTING_BAD_VALUE: "%" is not a valid choice for %. Choose one of: %.',
      coalesce(p_value, ''), p_key, array_to_string(v_allowed, ', ')
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  IF p_tenant_id IS NULL OR NOT (
       public.is_global_admin()
    OR (    public.can_edit_settings()
        AND EXISTS (SELECT 1 FROM public.users
                     WHERE id = (auth.uid())::text AND tenant_id = p_tenant_id))
  ) THEN
    RAISE EXCEPTION 'SHOP_SETTING_FORBIDDEN: Only the shop owner can change this.'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  INSERT INTO public.settings (tenant_id, key, value, deleted_at, updated_at)
  VALUES (p_tenant_id, p_key, to_jsonb(p_value), NULL, now())
  ON CONFLICT (tenant_id, key) DO UPDATE
     SET value = EXCLUDED.value, deleted_at = NULL, updated_at = now();

  RETURN jsonb_build_object('ok', true, 'key', p_key, 'value', p_value);
END
$function$;

REVOKE ALL ON FUNCTION public.set_shop_setting(uuid, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_shop_setting(uuid, text, text) TO authenticated, service_role;

COMMENT ON FUNCTION public.set_shop_setting(uuid, text, text) IS
  'Sets text_style / sync_mode / send_bills_mode for a shop. Owner, Settings-edit role or global admin; any plan. Returns {ok,key,value}.';

-- --------------------------------------------------------------
-- Close the direct door for the three keys.
-- NOT SECURITY DEFINER on purpose: current_user must be the caller's role
-- (authenticated/anon for a PostgREST client; the function owner inside
-- set_shop_setting and the restore functions).
-- --------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.guard_shop_preference_write()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'public'
AS $function$
DECLARE
  v_hit boolean := false;
BEGIN
  IF TG_OP <> 'INSERT' THEN
    IF OLD.key IN ('text_style','sync_mode','send_bills_mode') THEN v_hit := true; END IF;
  END IF;
  IF TG_OP <> 'DELETE' THEN
    IF NEW.key IN ('text_style','sync_mode','send_bills_mode') THEN v_hit := true; END IF;
  END IF;

  IF v_hit
     AND NOT public.is_restoring()
     AND current_user IN ('authenticated', 'anon') THEN
    RAISE EXCEPTION 'SHOP_SETTING_FORBIDDEN: Only the shop owner can change this.'
      USING ERRCODE = 'insufficient_privilege',
            HINT = 'Shop preferences are changed through set_shop_setting().';
  END IF;

  IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
  RETURN NEW;
END
$function$;

REVOKE ALL ON FUNCTION public.guard_shop_preference_write() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS settings_shop_preference_guard ON public.settings;
CREATE TRIGGER settings_shop_preference_guard
  BEFORE INSERT OR UPDATE OR DELETE ON public.settings
  FOR EACH ROW EXECUTE FUNCTION public.guard_shop_preference_write();
