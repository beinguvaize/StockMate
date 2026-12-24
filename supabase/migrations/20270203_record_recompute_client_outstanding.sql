-- ============================================================================
-- Record recompute_client_outstanding as production runs it; drop dev's stray
-- trigger-form overload
-- ============================================================================
--
-- History, not a change, in the style of 20270199-20270202. Production runs
-- public.recompute_client_outstanding(uuid, text) but no migration in this
-- repo creates it (20260722 only revoked it). This file re-creates it exactly
-- as production has it.
--
-- Production on 15 Dec 2026 (read from its catalog, pg_get_functiondef):
--   public.recompute_client_outstanding(uuid,text)
--     prosrc md5 c39d55a1fc2333e93cebe77c8648348a; plpgsql; VOLATILE;
--     SECURITY DEFINER; settings none; owner postgres
--     proacl {postgres=X/postgres,service_role=X/postgres}
--   No caller: no function body, policy, trigger, web, phone or edge-function
--   code calls it (the Settings button that did was removed on 30 Jun 2026).
--   It stays a service-role-only repair tool.
--
-- The stray overload. DEV also has public.recompute_client_outstanding(),
-- a trigger function (RETURNS trigger, prosrc md5
-- 459aa772eb4a3ea8065ffbcfb33e9890) left from the dashboard-built schema
-- before migrations: it summed invoices.grand_total - paid_amount into
-- clients.outstanding_balance. No trigger uses it on DEV, no function calls
-- it, no client code names it, and production does not have it. It is dropped
-- here, but only when it is that exact body, no trigger fires it and no
-- function body calls it; otherwise this file refuses and changes nothing.
-- (audit_function_overloads() never counted it, because it skips trigger
-- functions; schema_signature() did, as a DEV-only fn: entry.)
--
-- Safe on production: there the stray overload is absent, and the recorded
-- body must be byte-for-byte production's (md5 guard) before CREATE OR
-- REPLACE writes the same body, settings and grants. Checked after: body
-- md5, volatility, SECURITY DEFINER, settings, owner, language, grants, one
-- signature. Undo: supabase/tests/record_recompute_client_outstanding_undo.sql
-- ============================================================================

DO $guard$
DECLARE
  v_stray oid := to_regprocedure('public.recompute_client_outstanding()');
  v_sig   oid := to_regprocedure('public.recompute_client_outstanding(uuid,text)');
BEGIN
  IF v_stray IS NOT NULL THEN
    IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_stray) <> '459aa772eb4a3ea8065ffbcfb33e9890'
       OR (SELECT prorettype FROM pg_proc WHERE oid = v_stray) <> 'pg_catalog.trigger'::regtype THEN
      RAISE EXCEPTION 'recompute_client_outstanding() is not the known stray trigger function (md5 %); nothing changed',
        (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_stray);
    END IF;
    IF EXISTS (SELECT 1 FROM pg_trigger WHERE tgfoid = v_stray) THEN
      RAISE EXCEPTION 'recompute_client_outstanding() is used by trigger %; nothing changed',
        (SELECT string_agg(tgrelid::regclass::text || '.' || tgname, ', ') FROM pg_trigger WHERE tgfoid = v_stray);
    END IF;
    IF EXISTS (SELECT 1 FROM pg_proc WHERE oid <> v_stray AND prosrc ~ 'recompute_client_outstanding\s*\(\s*\)') THEN
      RAISE EXCEPTION 'a function body calls recompute_client_outstanding(); nothing changed';
    END IF;
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'recompute_client_outstanding'
        AND pronamespace = 'public'::regnamespace AND oid IS DISTINCT FROM v_stray) > 1 THEN
    RAISE EXCEPTION 'recompute_client_outstanding has more than one signature: resolve that first, nothing changed';
  END IF;
  IF v_sig IS NULL AND EXISTS (SELECT 1 FROM pg_proc WHERE proname = 'recompute_client_outstanding'
        AND pronamespace = 'public'::regnamespace AND oid IS DISTINCT FROM v_stray) THEN
    RAISE EXCEPTION 'recompute_client_outstanding exists with a different signature: not the recorded one, nothing changed';
  END IF;
  IF v_sig IS NOT NULL AND (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig) <> 'c39d55a1fc2333e93cebe77c8648348a' THEN
    RAISE EXCEPTION 'recompute_client_outstanding differs from the body recorded on 15 Dec 2026 (md5 %); re-record it, nothing changed',
      (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig);
  END IF;
END $guard$;

DROP FUNCTION IF EXISTS public.recompute_client_outstanding();

CREATE OR REPLACE FUNCTION public.recompute_client_outstanding(p_tenant_id uuid, p_client_id text DEFAULT NULL::text)
 RETURNS TABLE(client_id text, client_name text, before_value numeric, after_value numeric, delta numeric)
 LANGUAGE plpgsql
 SECURITY DEFINER
AS $function$
DECLARE
  cli RECORD;
BEGIN
  FOR cli IN
    SELECT id, name, COALESCE(outstanding_balance, 0) AS bal
    FROM public.clients c
    WHERE c.tenant_id = p_tenant_id
      AND c.deleted_at IS NULL
      AND (p_client_id IS NULL OR c.id = p_client_id)
  LOOP
    -- Delegate to _recalc_outstanding_for_client which already correctly
    -- filters deleted_at + voided_at and reads from sales.paidAmount
    -- (the source of truth after FIFO allocation on every payment).
    PERFORM public._recalc_outstanding_for_client(p_tenant_id, cli.id);

    SELECT COALESCE(c2.outstanding_balance, 0)
      INTO after_value
    FROM public.clients c2
    WHERE c2.id = cli.id AND c2.tenant_id = p_tenant_id;

    client_id    := cli.id;
    client_name  := cli.name;
    before_value := cli.bal;
    delta        := after_value - cli.bal;
    RETURN NEXT;
  END LOOP;
END;
$function$;

ALTER FUNCTION public.recompute_client_outstanding(uuid,text) OWNER TO postgres;
REVOKE ALL ON FUNCTION public.recompute_client_outstanding(uuid,text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.recompute_client_outstanding(uuid,text) TO service_role;

DO $check$
DECLARE
  v_sig oid := to_regprocedure('public.recompute_client_outstanding(uuid,text)');
BEGIN
  IF to_regprocedure('public.recompute_client_outstanding()') IS NOT NULL THEN
    RAISE EXCEPTION 'recompute_client_outstanding(): stray overload still there';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE proname = 'recompute_client_outstanding' AND pronamespace = 'public'::regnamespace) <> 1 THEN
    RAISE EXCEPTION 'recompute_client_outstanding: not exactly one signature';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig) <> 'c39d55a1fc2333e93cebe77c8648348a' THEN
    RAISE EXCEPTION 'recompute_client_outstanding: recorded body does not reproduce production''s (md5 %)',
      (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_sig);
  END IF;
  IF (SELECT provolatile::text || '|' || prosecdef::text || '|' || COALESCE(proconfig::text, '') || '|'
             || pg_get_userbyid(proowner)::text || '|' || (SELECT lanname::text FROM pg_language WHERE oid = prolang)
        FROM pg_proc WHERE oid = v_sig) IS DISTINCT FROM 'v|true||postgres|plpgsql' THEN
    RAISE EXCEPTION 'recompute_client_outstanding: volatility, SECURITY DEFINER, settings, owner or language differ';
  END IF;
  IF (SELECT array_agg(x::text ORDER BY x::text) FROM pg_proc p, unnest(p.proacl) x WHERE p.oid = v_sig)
     IS DISTINCT FROM ARRAY['postgres=X/postgres', 'service_role=X/postgres'] THEN
    RAISE EXCEPTION 'recompute_client_outstanding: grants differ from production''s';
  END IF;
END $check$;

NOTIFY pgrst, 'reload schema';
