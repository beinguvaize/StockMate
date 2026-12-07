-- A client with money owed either way cannot be deleted
-- ============================================================================
--
-- Reworked 6 Dec 2026 (was 20270105_c_client_delete_needs_settled_account).
-- New trigger and trigger function; no production body is replaced. It reads
-- _client_balance as 20270132 leaves it (receipts and their allocation), so it
-- is applied after 20270132. The balance does NOT include
-- clients.opening_balance (neither does _client_balance today): a client whose
-- only debt is an opening balance can still be deleted. Owner decision listed
-- in the PR.
--
-- Owner decision (Client Account mockup, board W6c): deleting a client who
-- still owes money, or holds an advance, is BLOCKED, so the amount does not
-- drop out of "Owed to you", reminders and the Clients list.
--
-- Before: nothing blocked it. The web, the desktop (also through its offline
-- queue) and the phone all delete a client by writing clients.deleted_at
-- (PATCH / update op); a raw DELETE is turned into the same update by
-- trg_soft_delete (soft_delete_row). No check in any app, hook or database.
--
-- After: a BEFORE UPDATE trigger on clients refuses the change of deleted_at
-- from NULL to a time while the client's balance is not zero. Because it sits
-- on the row, every path meets it: today's web PATCH, an old web bundle, an
-- installed phone, a desktop op queued offline weeks ago (it is refused when
-- the sync sends it and shows in Sync Diagnostics with this reason), and a
-- DELETE (soft_delete_row issues the guarded UPDATE). No app needs a new
-- call; the refusal reaches each as the write's error.
--
-- The balance is the server's own figure, _client_balance (bills, receipts,
-- returns), not the stored outstanding_balance. Zero means |balance| < 0.01.
--   > 0  MESSAGE 'This client still owes you 16,000.00 ...'  HINT CLIENT_OWES
--   < 0  MESSAGE 'This client has 500.00 paid in advance ...' HINT CLIENT_HAS_ADVANCE
-- Un-deleting (deleted_at back to NULL) and every other column are untouched.
--
-- Restore: the guard stands aside while a restore runs (is_restoring()).
-- Clients already deleted are not touched.
--
-- Signature checks below: the trigger and its function must not exist yet,
-- and _client_balance must be the 20270132 body (marker line).
--
-- Rollback:
--   DROP TRIGGER IF EXISTS trg_clients_delete_needs_settled ON public.clients;
--   DROP FUNCTION IF EXISTS public._trg_client_delete_needs_settled();

DO $guard$
BEGIN
  IF to_regprocedure('public._trg_client_delete_needs_settled()') IS NOT NULL
     OR EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = 'trg_clients_delete_needs_settled'
                  AND tgrelid = 'public.clients'::regclass) THEN
    RAISE EXCEPTION 'trg_clients_delete_needs_settled already exists: this migration has run, or something else defined it';
  END IF;
  IF position('-- collections_are_receipts (20270132)' IN
              (SELECT prosrc FROM pg_proc WHERE oid = 'public._client_balance(uuid,text)'::regprocedure)) = 0 THEN
    RAISE EXCEPTION '_client_balance is not the 20270132 body: apply 20270132_collections_are_receipts first.';
  END IF;
END
$guard$;

CREATE FUNCTION public._trg_client_delete_needs_settled()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
-- client_delete_needs_settled_account (20270135)
DECLARE
  v_bal numeric;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    RETURN NEW;
  END IF;

  IF OLD.deleted_at IS NOT NULL OR NEW.deleted_at IS NULL THEN
    RETURN NEW;
  END IF;

  v_bal := COALESCE(public._client_balance(NEW.tenant_id, NEW.id), 0);

  IF v_bal >= 0.01 THEN
    RAISE EXCEPTION USING
      MESSAGE = format('This client still owes you %s. Collect it, or settle the account, then delete. A client with money owed either way stays on your list so the amount is not lost.',
                       to_char(v_bal, 'FM999,999,999,990.00')),
      HINT    = 'CLIENT_OWES';
  ELSIF v_bal <= -0.01 THEN
    RAISE EXCEPTION USING
      MESSAGE = format('This client has %s paid in advance. Use it on a bill or pay it back, then delete. A client with money owed either way stays on your list so the amount is not lost.',
                       to_char(-v_bal, 'FM999,999,999,990.00')),
      HINT    = 'CLIENT_HAS_ADVANCE';
  END IF;

  RETURN NEW;
END;
$function$;

REVOKE ALL ON FUNCTION public._trg_client_delete_needs_settled() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public._trg_client_delete_needs_settled() TO authenticated, service_role;

CREATE TRIGGER trg_clients_delete_needs_settled
  BEFORE UPDATE OF deleted_at ON public.clients
  FOR EACH ROW
  WHEN (OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL)
  EXECUTE FUNCTION public._trg_client_delete_needs_settled();

NOTIFY pgrst, 'reload schema';
