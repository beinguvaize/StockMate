-- Backup-key recovery by sign-in: schema and RPC surface (item 2e)
-- ============================================================================
--
-- APPLIED to production on 6 Dec 2026. Prepared on branch tauri-spike. Design: src-tauri/BACKUP-LOCK.md
-- "Way (2)". The key service (the per-shop escrow key, SEK, in a KMS behind an
-- edge function) is NOT built: this holds and hands back only data keys that
-- are ALREADY wrapped under the SEK (wrapped_dk), so a database dump alone
-- opens no backup. The edge function that unwraps is a later step.
--
-- Opt-in per shop, only a shop owner, every use logged:
--   _backup_key_escrow_optin  one row per shop that turned it on (owner).
--   _backup_key_escrow        (tenant_id, key_id) -> wrapped_dk; rows are only
--                             added or revoked, never replaced.
--   _backup_key_escrow_log    every call, allowed or refused, with the reason.
-- Leading underscores: not in shop backups/restores (a restore must not bring
-- back a revoked key or drop a deposited one). RLS on, no grants to anon or
-- authenticated: reachable only through the functions below.
--
-- Functions (SECURITY DEFINER, tenant ALWAYS from the caller's own account,
-- never from an argument; owner = users.roles @> {OWNER} in that shop):
--   escrow_set_optin(p_on)           owner turns it on/off for the shop
--   escrow_put(p_key_id, p_wrapped)  owner deposits a wrapped key (opted in)
--   escrow_fetch(p_key_id)           owner, opted in, key not revoked, a
--                                    second factor (aal2) used within the last
--                                    5 minutes, at most 5 fetches per shop per
--                                    hour; returns the WRAPPED key only
--   escrow_revoke(p_key_id)          owner
--   escrow_log_list()                owner reads the shop's log
-- A refusal is RETURNED as {ok:false, reason} (not raised) so that its log row
-- is kept. Another shop's key is never found: the lookup is by the caller's
-- shop, so a member of shop B asking for shop A's key id gets not_found.
--
-- Old builds: nothing calls these. No existing object changes.

DO $chk$
BEGIN
  IF to_regclass('public._backup_key_escrow') IS NOT NULL THEN
    RAISE EXCEPTION '_backup_key_escrow already exists: this migration has run';
  END IF;
END
$chk$;

CREATE TABLE public._backup_key_escrow_optin (
  tenant_id  uuid PRIMARY KEY,
  enabled_by text        NOT NULL,
  enabled_at timestamptz NOT NULL DEFAULT now()
);
CREATE TABLE public._backup_key_escrow (
  tenant_id  uuid        NOT NULL,
  key_id     text        NOT NULL CHECK (key_id ~ '^[0-9a-f]{8,64}$'),
  wrapped_dk text        NOT NULL CHECK (length(wrapped_dk) BETWEEN 40 AND 400),
  created_by text        NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  revoked_at timestamptz,
  PRIMARY KEY (tenant_id, key_id)
);
CREATE TABLE public._backup_key_escrow_log (
  id        bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  tenant_id uuid,
  actor     text,
  action    text        NOT NULL,
  key_id    text,
  outcome   text        NOT NULL,
  at        timestamptz NOT NULL DEFAULT now()
);
CREATE INDEX _backup_key_escrow_log_rate ON public._backup_key_escrow_log (tenant_id, action, at);
ALTER TABLE public._backup_key_escrow_optin ENABLE ROW LEVEL SECURITY;
ALTER TABLE public._backup_key_escrow       ENABLE ROW LEVEL SECURITY;
ALTER TABLE public._backup_key_escrow_log   ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public._backup_key_escrow_optin, public._backup_key_escrow, public._backup_key_escrow_log
  FROM PUBLIC, anon, authenticated;

-- The caller's shop if the caller is an owner of it, else NULL.
CREATE FUNCTION public._escrow_owner_tenant()
 RETURNS uuid
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  SELECT u.tenant_id FROM public.users u
   WHERE u.id = (auth.uid())::text AND u.deleted_at IS NULL
     AND COALESCE(u.status, 'ACTIVE') = 'ACTIVE' AND u.roles @> ARRAY['OWNER']::text[]
   LIMIT 1
$function$;
REVOKE ALL ON FUNCTION public._escrow_owner_tenant() FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public._escrow_log(p_tenant uuid, p_action text, p_key text, p_outcome text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
BEGIN
  INSERT INTO public._backup_key_escrow_log (tenant_id, actor, action, key_id, outcome)
  VALUES (COALESCE(p_tenant, public.current_tenant_id()), (auth.uid())::text, p_action, left(p_key, 64), p_outcome);
  RETURN CASE WHEN p_outcome = 'ok' THEN jsonb_build_object('ok', true)
              ELSE jsonb_build_object('ok', false, 'reason', p_outcome) END;
END
$function$;
REVOKE ALL ON FUNCTION public._escrow_log(uuid, text, text, text) FROM PUBLIC, anon, authenticated;

CREATE FUNCTION public.escrow_set_optin(p_on boolean)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_t uuid := public._escrow_owner_tenant();
BEGIN
  IF v_t IS NULL THEN RETURN public._escrow_log(NULL, 'optin', NULL, 'not_owner'); END IF;
  IF p_on THEN
    INSERT INTO public._backup_key_escrow_optin (tenant_id, enabled_by) VALUES (v_t, (auth.uid())::text)
    ON CONFLICT (tenant_id) DO NOTHING;
  ELSE
    -- off: no new deposits or fetches; deposited keys are revoked too
    DELETE FROM public._backup_key_escrow_optin WHERE tenant_id = v_t;
    UPDATE public._backup_key_escrow SET revoked_at = now() WHERE tenant_id = v_t AND revoked_at IS NULL;
  END IF;
  RETURN public._escrow_log(v_t, CASE WHEN p_on THEN 'optin' ELSE 'optout' END, NULL, 'ok');
END
$function$;

CREATE FUNCTION public.escrow_put(p_key_id text, p_wrapped_dk text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_t   uuid := public._escrow_owner_tenant();
  v_old public._backup_key_escrow;
BEGIN
  IF v_t IS NULL THEN RETURN public._escrow_log(NULL, 'put', p_key_id, 'not_owner'); END IF;
  IF NOT EXISTS (SELECT 1 FROM public._backup_key_escrow_optin WHERE tenant_id = v_t) THEN
    RETURN public._escrow_log(v_t, 'put', p_key_id, 'not_opted_in');
  END IF;
  IF p_key_id IS NULL OR p_key_id !~ '^[0-9a-f]{8,64}$'
     OR p_wrapped_dk IS NULL OR length(p_wrapped_dk) NOT BETWEEN 40 AND 400 THEN
    RETURN public._escrow_log(v_t, 'put', p_key_id, 'invalid');
  END IF;
  SELECT * INTO v_old FROM public._backup_key_escrow WHERE tenant_id = v_t AND key_id = p_key_id;
  IF FOUND THEN
    -- keys are only added: the same deposit again is fine, a different one is refused
    RETURN public._escrow_log(v_t, 'put', p_key_id,
             CASE WHEN v_old.wrapped_dk = p_wrapped_dk AND v_old.revoked_at IS NULL THEN 'ok' ELSE 'exists' END);
  END IF;
  INSERT INTO public._backup_key_escrow (tenant_id, key_id, wrapped_dk, created_by)
  VALUES (v_t, p_key_id, p_wrapped_dk, (auth.uid())::text);
  RETURN public._escrow_log(v_t, 'put', p_key_id, 'ok');
END
$function$;

CREATE FUNCTION public.escrow_fetch(p_key_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_t      uuid := public._escrow_owner_tenant();
  v_claims jsonb := NULLIF(current_setting('request.jwt.claims', true), '')::jsonb;
  v_last   bigint;
  v_row    public._backup_key_escrow;
BEGIN
  IF v_t IS NULL THEN RETURN public._escrow_log(NULL, 'fetch', p_key_id, 'not_owner'); END IF;
  IF NOT EXISTS (SELECT 1 FROM public._backup_key_escrow_optin WHERE tenant_id = v_t) THEN
    RETURN public._escrow_log(v_t, 'fetch', p_key_id, 'not_opted_in');
  END IF;
  -- a second factor used within the last 5 minutes (Supabase: aal2 and amr timestamps)
  SELECT max((e->>'timestamp')::bigint) INTO v_last
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(v_claims->'amr') = 'array' THEN v_claims->'amr' ELSE '[]'::jsonb END) e
   WHERE e->>'timestamp' ~ '^[0-9]{1,12}$';
  IF COALESCE(v_claims->>'aal', '') <> 'aal2' OR v_last IS NULL OR v_last < extract(epoch from now()) - 300 THEN
    RETURN public._escrow_log(v_t, 'fetch', p_key_id, 'reauth_required');
  END IF;
  IF (SELECT count(*) FROM public._backup_key_escrow_log
       WHERE tenant_id = v_t AND action = 'fetch' AND outcome = 'ok' AND at > now() - interval '1 hour') >= 5 THEN
    RETURN public._escrow_log(v_t, 'fetch', p_key_id, 'rate_limited');
  END IF;
  SELECT * INTO v_row FROM public._backup_key_escrow WHERE tenant_id = v_t AND key_id = p_key_id;
  IF NOT FOUND THEN RETURN public._escrow_log(v_t, 'fetch', p_key_id, 'not_found'); END IF;
  IF v_row.revoked_at IS NOT NULL THEN RETURN public._escrow_log(v_t, 'fetch', p_key_id, 'revoked'); END IF;
  PERFORM public._escrow_log(v_t, 'fetch', p_key_id, 'ok');
  RETURN jsonb_build_object('ok', true, 'tenant_id', v_t, 'key_id', v_row.key_id, 'wrapped_dk', v_row.wrapped_dk);
END
$function$;

CREATE FUNCTION public.escrow_revoke(p_key_id text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_t uuid := public._escrow_owner_tenant();
BEGIN
  IF v_t IS NULL THEN RETURN public._escrow_log(NULL, 'revoke', p_key_id, 'not_owner'); END IF;
  UPDATE public._backup_key_escrow SET revoked_at = now()
   WHERE tenant_id = v_t AND key_id = p_key_id AND revoked_at IS NULL;
  RETURN public._escrow_log(v_t, 'revoke', p_key_id, CASE WHEN FOUND THEN 'ok' ELSE 'not_found' END);
END
$function$;

CREATE FUNCTION public.escrow_log_list()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_t uuid := public._escrow_owner_tenant();
BEGIN
  IF v_t IS NULL THEN RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege'; END IF;
  RETURN COALESCE((SELECT jsonb_agg(jsonb_build_object('at', at, 'actor', actor, 'action', action, 'key_id', key_id, 'outcome', outcome) ORDER BY id DESC)
                     FROM (SELECT * FROM public._backup_key_escrow_log WHERE tenant_id = v_t ORDER BY id DESC LIMIT 500) l), '[]'::jsonb);
END
$function$;

DO $g$
DECLARE f text;
BEGIN
  FOREACH f IN ARRAY ARRAY['escrow_set_optin(boolean)', 'escrow_put(text, text)', 'escrow_fetch(text)',
                           'escrow_revoke(text)', 'escrow_log_list()'] LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION public.%s FROM PUBLIC, anon', f);
    EXECUTE format('GRANT EXECUTE ON FUNCTION public.%s TO authenticated, service_role', f);
  END LOOP;
END
$g$;

NOTIFY pgrst, 'reload schema';
