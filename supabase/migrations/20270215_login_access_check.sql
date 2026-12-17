-- ==============================================================
-- 20270215: login_access_check() - may the caller end or allow a login's sessions?
-- ==============================================================
-- Used by the edge function login-access, which calls it AS THE CALLER (their
-- JWT) before it bans or unbans the login through the Supabase admin API.
-- The ban only ever follows what the users row already says:
--   'off' needs the login already switched off or removed (20270212 rule);
--   'on'  needs the login already active.
-- So this cannot be used to lock out a working login.
--
-- Refused (RAISE, HINT says which, the message is shown as is):
--   not_signed_in  no caller
--   forbidden      the caller may not manage logins (can_manage_users(), the
--                  rule the Users page uses; an off caller is refused by it),
--                  the target is the caller, the target is a platform admin,
--                  or the target is an OWNER and the caller is not one
--   not_found      the target is not a login of the caller's shop
--   conflict       the users row does not match the request, or ending the
--                  sessions of this owner would leave the shop with no
--                  active owner
-- Returns {ok: true, user_id}.
-- Undo: DROP FUNCTION public.login_access_check(text, text);
--       DROP FUNCTION public.login_access_list();

SET lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.login_access_check(p_user_id text, p_state text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $f$
DECLARE
  v_uid text := (auth.uid())::text;
  v_t   uuid;
  u     record;
  v_off boolean;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'LOGIN_ACCESS: Please sign in again.' USING HINT = 'not_signed_in';
  END IF;
  IF p_state IS NULL OR p_state NOT IN ('on', 'off') THEN
    RAISE EXCEPTION 'LOGIN_ACCESS: Say on or off.' USING HINT = 'conflict';
  END IF;
  IF NOT public.can_manage_users() THEN
    RAISE EXCEPTION 'LOGIN_ACCESS: Your login cannot manage logins in this shop.' USING HINT = 'forbidden';
  END IF;
  v_t := public.current_tenant_id();
  SELECT x.id, x.roles, x.status, x.deleted_at INTO u
    FROM public.users x WHERE x.id = p_user_id AND x.tenant_id = v_t;
  IF NOT FOUND OR v_t IS NULL THEN
    RAISE EXCEPTION 'LOGIN_ACCESS: That login is not in your shop.' USING HINT = 'not_found';
  END IF;
  IF p_user_id = v_uid THEN
    RAISE EXCEPTION 'LOGIN_ACCESS: You cannot change your own login here.' USING HINT = 'forbidden';
  END IF;
  IF COALESCE(u.roles @> ARRAY['GLOBAL_ADMIN']::text[], false) THEN
    RAISE EXCEPTION 'LOGIN_ACCESS: A platform admin is not changed from here.' USING HINT = 'forbidden';
  END IF;
  -- A manager with Users edit may not end or allow an OWNER's sessions: only
  -- another owner (or a platform admin) may (Tester, 17 Dec).
  IF COALESCE(u.roles @> ARRAY['OWNER']::text[], false)
     AND NOT EXISTS (SELECT 1 FROM public.users c
                      WHERE c.id = v_uid AND c.tenant_id = v_t AND c.roles @> ARRAY['OWNER']::text[])
     AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'LOGIN_ACCESS: Only an owner can change an owner''s login.' USING HINT = 'forbidden';
  END IF;
  v_off := u.deleted_at IS NOT NULL OR upper(regexp_replace(coalesce(u.status, ''), '\s', '', 'g')) = 'INACTIVE';
  IF p_state = 'off' AND NOT v_off THEN
    RAISE EXCEPTION 'LOGIN_ACCESS: Switch the login off first.' USING HINT = 'conflict';
  END IF;
  IF p_state = 'on' AND v_off THEN
    RAISE EXCEPTION 'LOGIN_ACCESS: Switch the login on first.' USING HINT = 'conflict';
  END IF;
  IF p_state = 'off' AND COALESCE(u.roles @> ARRAY['OWNER']::text[], false)
     AND NOT EXISTS (SELECT 1 FROM public.users o
                      WHERE o.tenant_id = v_t AND o.id <> p_user_id AND o.roles @> ARRAY['OWNER']::text[]
                        AND o.deleted_at IS NULL
                        AND upper(regexp_replace(coalesce(o.status, ''), '\s', '', 'g')) <> 'INACTIVE') THEN
    RAISE EXCEPTION 'LOGIN_ACCESS: The shop must keep one owner who can sign in.' USING HINT = 'conflict';
  END IF;
  RETURN jsonb_build_object('ok', true, 'user_id', p_user_id);
END
$f$;

REVOKE ALL ON FUNCTION public.login_access_check(text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.login_access_check(text, text) TO authenticated;

-- login_access_list(): for login-access "sync". Every login of the caller's
-- shop that login_access_check would let the caller change, with the state
-- its users row says ('on' | 'off'). Same rules, same refusals for the
-- caller; returns ids and states only.
CREATE OR REPLACE FUNCTION public.login_access_list()
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $f$
DECLARE
  v_uid text := (auth.uid())::text;
  v_t   uuid;
  v_own boolean;
BEGIN
  IF v_uid IS NULL THEN
    RAISE EXCEPTION 'LOGIN_ACCESS: Please sign in again.' USING HINT = 'not_signed_in';
  END IF;
  IF NOT public.can_manage_users() THEN
    RAISE EXCEPTION 'LOGIN_ACCESS: Your login cannot manage logins in this shop.' USING HINT = 'forbidden';
  END IF;
  v_t := public.current_tenant_id();
  IF v_t IS NULL THEN
    RAISE EXCEPTION 'LOGIN_ACCESS: That login is not in your shop.' USING HINT = 'not_found';
  END IF;
  v_own := public.is_global_admin() OR EXISTS (SELECT 1 FROM public.users c
             WHERE c.id = v_uid AND c.tenant_id = v_t AND c.roles @> ARRAY['OWNER']::text[]);
  RETURN COALESCE((
    SELECT jsonb_agg(jsonb_build_object('user_id', x.id,
             'state', CASE WHEN x.deleted_at IS NOT NULL
                             OR upper(regexp_replace(coalesce(x.status, ''), '\s', '', 'g')) = 'INACTIVE'
                           THEN 'off' ELSE 'on' END) ORDER BY x.id)
      FROM public.users x
     WHERE x.tenant_id = v_t
       AND x.id <> v_uid
       AND NOT COALESCE(x.roles @> ARRAY['GLOBAL_ADMIN']::text[], false)
       AND (v_own OR NOT COALESCE(x.roles @> ARRAY['OWNER']::text[], false))), '[]'::jsonb);
END
$f$;

REVOKE ALL ON FUNCTION public.login_access_list() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.login_access_list() TO authenticated;
