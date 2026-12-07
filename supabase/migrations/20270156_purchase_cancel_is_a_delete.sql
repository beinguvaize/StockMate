-- Marking a purchase Cancelled is refused: cancelling is deleting
-- ============================================================================
--
-- The fault (read 6 Dec 2026):
--   purchases.status is a label. process_purchase always writes 'RECEIVED'
--   and adds the stock, the batch, the supplier's balance, the cash-book row
--   and the GL journal at once; nothing on the server reads status again.
--   So writing status = 'CANCELLED' takes nothing back: the stock, the batch,
--   what the bill added to the supplier, the money paid and the journal all
--   stay, while lists show the bill as Cancelled (struck through, left out of
--   some totals and of price history). The books and the screens disagree.
--   Who can write it (a bare PATCH /purchases {status}):
--     * phone 1.7.43 and older: the red "Cancel" button on a purchase,
--       received ones included (removed in 1.7.44, PR 257);
--     * web and desktop (all versions, 1.6.31 included): the bill menu's
--       "Mark as > Cancelled" in the Bill register.
--   Production on 6 Dec 2026: 0 cancelled purchases (every row RECEIVED), so
--   nothing to repair today.
--
-- After: a BEFORE UPDATE OF status trigger refuses a change TO Cancelled
-- (any case, any spaces) made straight from an app (current_user anon /
-- authenticated) with:
--   "To cancel a purchase, delete it. Deleting takes its stock back out and
--    what it added to the supplier. (Support code DB-06)"
-- delete_purchase is the way to take a purchase back, and it already refuses
-- in plain words when goods were sold, returned or paid for.
-- Pending / Ordered / Received and "Restore order" (Cancelled -> Ordered) are
-- untouched. SECURITY DEFINER functions (none sets status today), the service
-- role, cron, migrations and a restore pass.
--
-- Guards: is_restoring as production has it; no public function writes
-- purchases.status (so none can be caught by this); $post$ self-check;
-- closed to PUBLIC/anon/authenticated.
--
-- Rollback:
--   DROP TRIGGER trg_purchases_cancel_is_a_delete ON public.purchases;
--   DROP FUNCTION public._trg_purchase_cancel_is_a_delete();

DO $guard$
DECLARE v_bad text;
BEGIN
  IF to_regprocedure('public._trg_purchase_cancel_is_a_delete()') IS NOT NULL
     OR EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.purchases'::regclass
                  AND tgname = 'trg_purchases_cancel_is_a_delete') THEN
    RAISE EXCEPTION 'trg_purchases_cancel_is_a_delete already exists: this migration has run, or something else defined it';
  END IF;
  IF to_regprocedure('public.is_restoring()') IS NULL
     OR md5(pg_get_functiondef('public.is_restoring()'::regprocedure)) <> '3f9de2eeb72c30a9cd1e013c65703ad8' THEN
    RAISE EXCEPTION 'is_restoring() is missing or not the body production had on 6 Dec 2026';
  END IF;
  SELECT string_agg(p.oid::regprocedure::text, ', ') INTO v_bad
    FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace
     AND p.prosrc ~* 'update\s+(public\.)?purchases\s+set[^;]*status';
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION 'these functions write purchases.status; check them before applying: %', v_bad;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_schema = 'public'
                  AND table_name = 'purchases' AND column_name = 'status') THEN
    RAISE EXCEPTION 'purchases.status does not exist';
  END IF;
END
$guard$;

CREATE FUNCTION public._trg_purchase_cancel_is_a_delete()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'public'
AS $function$
-- purchase_cancel_is_a_delete (20270156)
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    RETURN NEW;
  END IF;

  -- Only a bare table write from an app; server functions, the service role,
  -- cron and migrations pass.
  IF current_user::text NOT IN ('anon', 'authenticated') THEN
    RETURN NEW;
  END IF;

  RAISE EXCEPTION USING
    MESSAGE = 'To cancel a purchase, delete it. Deleting takes its stock back out and what it added to the supplier. (Support code DB-06)',
    DETAIL  = 'Marking a purchase Cancelled changed only its label: the stock, the supplier''s balance and the money stayed in the books.',
    HINT    = 'PURCHASE_CANCEL_IS_DELETE';
END;
$function$;

REVOKE ALL ON FUNCTION public._trg_purchase_cancel_is_a_delete() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._trg_purchase_cancel_is_a_delete() TO service_role;

CREATE TRIGGER trg_purchases_cancel_is_a_delete
  BEFORE UPDATE OF status ON public.purchases
  FOR EACH ROW
  WHEN (upper(btrim(COALESCE(NEW.status, ''))) = 'CANCELLED'
        AND upper(btrim(COALESCE(OLD.status, ''))) IS DISTINCT FROM 'CANCELLED')
  EXECUTE FUNCTION public._trg_purchase_cancel_is_a_delete();

-- ── what was meant is what landed ───────────────────────────────────────────
DO $post$
DECLARE v_src text;
BEGIN
  SELECT prosrc INTO v_src FROM pg_proc WHERE oid = 'public._trg_purchase_cancel_is_a_delete()'::regprocedure;
  IF position('public.is_restoring()' IN v_src) = 0
     OR position('current_user::text NOT IN (''anon'', ''authenticated'')' IN v_src) = 0 THEN
    RAISE EXCEPTION '_trg_purchase_cancel_is_a_delete lost its restore guard or its API-role test';
  END IF;
  IF (SELECT prosecdef FROM pg_proc WHERE oid = 'public._trg_purchase_cancel_is_a_delete()'::regprocedure) THEN
    RAISE EXCEPTION '_trg_purchase_cancel_is_a_delete must not be SECURITY DEFINER (current_user must be the caller)';
  END IF;
  IF has_function_privilege('anon', 'public._trg_purchase_cancel_is_a_delete()', 'EXECUTE')
     OR has_function_privilege('authenticated', 'public._trg_purchase_cancel_is_a_delete()', 'EXECUTE')
     OR EXISTS (SELECT 1 FROM pg_proc p, aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a
                 WHERE p.oid = 'public._trg_purchase_cancel_is_a_delete()'::regprocedure AND a.grantee = 0) THEN
    RAISE EXCEPTION '_trg_purchase_cancel_is_a_delete is callable by PUBLIC, anon or authenticated';
  END IF;
  IF NOT has_function_privilege('authenticated', 'public.is_restoring()', 'EXECUTE') THEN
    RAISE EXCEPTION 'signed-in apps cannot run is_restoring(), which this trigger calls as them';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'public.purchases'::regclass
                  AND tgname = 'trg_purchases_cancel_is_a_delete' AND tgenabled = 'O') THEN
    RAISE EXCEPTION 'trg_purchases_cancel_is_a_delete is not enabled';
  END IF;
END
$post$;

NOTIFY pgrst, 'reload schema';
