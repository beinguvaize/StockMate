-- A purchase is deleted only through delete_purchase: old app builds that
-- delete it the old way are refused with "Update the app"
-- ============================================================================
--
-- Owner decision (6 Dec 2026): the server refuses purchase deletes from old
-- app builds.
--
-- What "old builds" do, read from the tagged releases (6 Dec 2026):
--   * Desktop 1.6.30 and older (the web bundle is packed into the installer,
--     electron/main.cjs loadFile) delete a purchase with a bare
--       PATCH /purchases?id=eq.X  { deleted_at: now }
--     (usePurchases.remove before PR 258). That leaves the stock, the batch
--     and the supplier's balance behind ("This will NOT reverse inventory").
--     Desktop 1.6.31 and the web call delete_purchase.
--   * Phone 1.7.43 and older never delete a purchase (they can only mark one
--     Cancelled). Phone 1.7.44+ always calls delete_purchase and always sends
--     p_whole_bill. So no released phone calls delete_purchase "the old way";
--     the only build that calls it without the one-line choice is an unreleased
--     test APK (1.7.43+161), and it sends exactly what 1.7.44 sends for a whole
--     bill, so nothing in the call can tell them apart. delete_purchase itself
--     is therefore NOT changed (no new argument, no new overload).
--
-- After: two triggers on public.purchases refuse a delete that does not come
-- through a server function:
--   trg_purchases_delete_through_rpc        BEFORE DELETE
--   trg_purchases_delete_through_rpc_soft   BEFORE UPDATE OF deleted_at
--                                           WHEN NULL -> set
-- "Direct" = the statement runs as the signed-in API role itself
-- (current_user anon / authenticated). delete_purchase and edit_purchase_bill
-- are SECURITY DEFINER (owner postgres), so inside them current_user is
-- postgres and they pass; so do the service role, pg_cron and migrations.
-- trg_soft_delete (soft_delete_row, SECURITY DEFINER) turns a DELETE into an
-- UPDATE run as postgres, which is why the DELETE trigger is needed too; its
-- name sorts before trg_soft_delete so it is judged first.
-- A restore (app.restoring) stands aside. Un-delete is untouched.
--
-- Refusal: "Update the app to delete a purchase. (Support code SRV-03)".
-- The code is in the message itself because desktop 1.6.30 shows only
-- "Delete failed: " + the server's message (no code lookup). HINT
-- APP_UPDATE_REQUIRED.
--
-- Guard: delete_purchase and edit_purchase_bill must be the bodies production
-- has (md5 of pg_get_functiondef, 6 Dec 2026), SECURITY DEFINER and owned by
-- postgres, and no other public function may soft-delete purchases.
-- v_strict: on production every function named here must exist and match.
-- (supabase/tests/purchase_delete_through_rpc_local.sh runs a copy with it
-- set to false, against stand-ins.)
--
-- Rollback:
--   DROP TRIGGER trg_purchases_delete_through_rpc ON public.purchases;
--   DROP TRIGGER trg_purchases_delete_through_rpc_soft ON public.purchases;
--   DROP FUNCTION public._trg_purchase_delete_through_rpc();

DO $guard$
DECLARE
  v_strict boolean := true;
  r record;
  v_bad text;
BEGIN
  IF to_regprocedure('public._trg_purchase_delete_through_rpc()') IS NOT NULL
     OR EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.purchases'::regclass
                  AND tgname IN ('trg_purchases_delete_through_rpc', 'trg_purchases_delete_through_rpc_soft')) THEN
    RAISE EXCEPTION 'trg_purchases_delete_through_rpc already exists: this migration has run, or something else defined it';
  END IF;
  FOR r IN SELECT * FROM (VALUES
    ('public.delete_purchase(uuid,text,boolean)', '8fbbd951c6675005d5eb7d765168be58'),
    ('public.edit_purchase_bill(uuid,text,text,text,text,text,jsonb,text,text)', 'b0d618a04e5043352f1149c6c93656b7'),
    ('public.soft_delete_row()', '181233cab42306902b351b682a288c9e'),
    ('public.is_restoring()', '3f9de2eeb72c30a9cd1e013c65703ad8')
  ) AS t(sig, md5) LOOP
    IF to_regprocedure(r.sig) IS NULL THEN
      RAISE EXCEPTION '% does not exist', r.sig;
    END IF;
    IF md5(pg_get_functiondef(r.sig::regprocedure)) <> r.md5 THEN
      IF v_strict THEN
        RAISE EXCEPTION '% is not the body production had on 6 Dec 2026 (md5 %): re-read it before applying',
          r.sig, md5(pg_get_functiondef(r.sig::regprocedure));
      END IF;
      RAISE NOTICE 'not the production body here (non-strict): %', r.sig;
    END IF;
  END LOOP;
  -- the only writers of purchases.deleted_at run as their owner
  SELECT string_agg(p.oid::regprocedure::text, ', ') INTO v_bad
    FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND (p.prosrc ~* 'update\s+(public\.)?purchases\s+set[^;]*deleted_at'
          OR p.prosrc ~* 'delete\s+from\s+(public\.)?purchases\M')
     AND NOT (p.prosecdef AND pg_get_userbyid(p.proowner) NOT IN ('anon', 'authenticated'));
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'these functions delete purchases as the caller and would be refused: %', v_bad;
  END IF;
  -- one delete_purchase only (no overload to confuse callers)
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'delete_purchase') <> 1 THEN
    RAISE EXCEPTION 'delete_purchase has more than one signature';
  END IF;
END
$guard$;

CREATE FUNCTION public._trg_purchase_delete_through_rpc()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
-- purchase_delete_only_through_delete_purchase (20270152)
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  -- Inside delete_purchase / edit_purchase_bill (SECURITY DEFINER) this is
  -- their owner; for the service role, cron and migrations it is not an API
  -- role either. Only a bare table write from an app is refused.
  IF current_user::text NOT IN ('anon', 'authenticated') THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  RAISE EXCEPTION USING
    MESSAGE = 'Update the app to delete a purchase. (Support code SRV-03)',
    DETAIL  = 'This version of the app deletes a purchase without taking its stock and the supplier''s balance back. The updated app does both.',
    HINT    = 'APP_UPDATE_REQUIRED';
END;
$function$;

REVOKE ALL ON FUNCTION public._trg_purchase_delete_through_rpc() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._trg_purchase_delete_through_rpc() TO service_role;

CREATE TRIGGER trg_purchases_delete_through_rpc
  BEFORE DELETE ON public.purchases
  FOR EACH ROW
  EXECUTE FUNCTION public._trg_purchase_delete_through_rpc();

CREATE TRIGGER trg_purchases_delete_through_rpc_soft
  BEFORE UPDATE OF deleted_at ON public.purchases
  FOR EACH ROW
  WHEN (OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL)
  EXECUTE FUNCTION public._trg_purchase_delete_through_rpc();

-- ── what was meant is what landed ───────────────────────────────────────────
DO $post$
DECLARE v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public._trg_purchase_delete_through_rpc()'::regprocedure;
  IF position('public.is_restoring()' IN v_src) = 0
     OR position('current_user::text NOT IN (''anon'', ''authenticated'')' IN v_src) = 0 THEN
    RAISE EXCEPTION '_trg_purchase_delete_through_rpc lost its restore guard or its API-role test';
  END IF;
  -- SECURITY INVOKER on purpose: current_user must be the caller's
  IF (SELECT prosecdef FROM pg_proc WHERE oid = 'public._trg_purchase_delete_through_rpc()'::regprocedure) THEN
    RAISE EXCEPTION '_trg_purchase_delete_through_rpc must not be SECURITY DEFINER';
  END IF;
  IF has_function_privilege('anon', 'public._trg_purchase_delete_through_rpc()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._trg_purchase_delete_through_rpc()', 'EXECUTE')
     OR EXISTS (SELECT 1 FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
                 WHERE p.oid = 'public._trg_purchase_delete_through_rpc()'::regprocedure AND a.grantee = 0) THEN
    RAISE EXCEPTION '_trg_purchase_delete_through_rpc is callable by PUBLIC, anon or authenticated';
  END IF;
  IF (SELECT count(*) FROM pg_trigger t
       WHERE t.tgrelid = 'public.purchases'::regclass AND t.tgenabled = 'O'
         AND t.tgfoid = 'public._trg_purchase_delete_through_rpc()'::regprocedure) <> 2 THEN
    RAISE EXCEPTION 'purchases does not have both delete-through-rpc triggers enabled';
  END IF;
  -- an invoker trigger: the signed-in role must be able to run what it calls
  IF NOT has_function_privilege('authenticated', 'public.is_restoring()', 'EXECUTE') THEN
    RAISE EXCEPTION 'signed-in apps cannot run is_restoring(), which this trigger calls as them';
  END IF;
  -- delete_purchase untouched: one signature, still callable by signed-in apps
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'delete_purchase') <> 1
     OR NOT has_function_privilege('authenticated', 'public.delete_purchase(uuid,text,boolean)', 'EXECUTE') THEN
    RAISE EXCEPTION 'delete_purchase changed or lost EXECUTE for signed-in apps';
  END IF;
END
$post$;

NOTIFY pgrst, 'reload schema';
