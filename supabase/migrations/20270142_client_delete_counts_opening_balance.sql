-- A client with an opening balance cannot be deleted either
-- ============================================================================
--
-- Owner decision (6 Dec 2026): "block opening balance delete".
--
-- Before (20270135, on production): the BEFORE UPDATE OF deleted_at trigger
-- trg_clients_delete_needs_settled refuses deleting a client whose
-- _client_balance is not zero. _client_balance is bills - receipts - returns;
-- it does not read clients.opening_balance, so a client whose only debt (or
-- credit) is an opening balance is deleted without a word.
--
-- What the opening balance is, from production's own definitions (6 Dec):
--   * clients.opening_balance numeric DEFAULT 0, clients.opening_balance_type
--     text DEFAULT 'debit'. 'debit' = the client owes the shop (Receivables
--     side); 'credit' = the shop owes the client (an advance).
--   * No function reads clients.opening_balance: not _client_balance, not
--     _recalc_outstanding_for_client (outstanding_balance = _client_balance,
--     exactly), not _fifo_replay_client_payments (receipts are spread over
--     bills only, so a receipt never pays an opening balance down), not the
--     GL. It is a fixed figure.
--   * Every Client Account screen (web, desktop = the web bundle, phone) shows
--     clients.outstanding_balance as "Owes you" / "Advance". None shows the
--     opening balance.
--
-- After: the trigger function only (same trigger, same signature, same
-- grants). The amount it judges is:
--   1. _client_balance, the figure every screen shows, when it is not zero;
--   2. otherwise the opening balance, signed by its type (credit = advance).
-- So a delete is refused when the screen shows money owed either way (as
-- before), and also when the screen shows zero but an opening balance stands.
-- An opening balance is never netted against an advance: no receipt ever
-- offsets it, and the screen would still show the advance. Example: opening
-- 500 owed + an unallocated receipt of 500 -> the screen shows 500 advance ->
-- refused, CLIENT_HAS_ADVANCE 500.00.
-- The opening balance is read from OLD, so one write that zeroes it and
-- deletes the client is still judged on what stood.
--
-- Messages and HINT codes are unchanged (CLIENT_OWES / CLIENT_HAS_ADVANCE).
-- _client_balance, receipts, statements and every other caller: untouched.
-- Restore: still stands aside under is_restoring(). Un-delete: untouched.
--
-- Guard: the live function must be exactly the 20270135 body as production
-- has it (md5 of pg_get_functiondef, read 6 Dec 2026).
--
-- Rollback: re-run the CREATE OR REPLACE FUNCTION block of
-- 20270135_client_delete_needs_settled_account.sql, then
--   REVOKE ALL ON FUNCTION public._trg_client_delete_needs_settled() FROM PUBLIC, anon, authenticated;
--   GRANT EXECUTE ON FUNCTION public._trg_client_delete_needs_settled() TO service_role;

DO $guard$
BEGIN
  IF to_regprocedure('public._trg_client_delete_needs_settled()') IS NULL THEN
    RAISE EXCEPTION '_trg_client_delete_needs_settled() does not exist: apply 20270135 first';
  END IF;
  IF md5(pg_get_functiondef('public._trg_client_delete_needs_settled()'::regprocedure))
     <> '2de5437061b4651a45511d7bf6006ebd' THEN
    RAISE EXCEPTION '_trg_client_delete_needs_settled is not the 20270135 body production has (md5 %): re-read it before applying',
      md5(pg_get_functiondef('public._trg_client_delete_needs_settled()'::regprocedure));
  END IF;
END
$guard$;

CREATE OR REPLACE FUNCTION public._trg_client_delete_needs_settled()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
-- client_delete_needs_settled_account (20270135)
-- client_delete_counts_opening_balance (20270142)
DECLARE
  v_bal  numeric;
  v_open numeric;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    RETURN NEW;
  END IF;

  IF OLD.deleted_at IS NOT NULL OR NEW.deleted_at IS NULL THEN
    RETURN NEW;
  END IF;

  -- What the Client Account screen shows (outstanding_balance is this).
  v_bal := COALESCE(public._client_balance(NEW.tenant_id, NEW.id), 0);

  -- Shown zero: an opening balance still counts. It is a fixed figure that no
  -- receipt pays down; 'credit' is money the shop holds for the client.
  IF abs(v_bal) < 0.01 THEN
    v_open := COALESCE(OLD.opening_balance, 0);
    IF lower(COALESCE(OLD.opening_balance_type, 'debit')) = 'credit' THEN
      v_open := -v_open;
    END IF;
    v_bal := ROUND(v_open, 2);
  END IF;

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

-- Production has it closed to PUBLIC, anon and authenticated: keep that (a
-- trigger function needs no EXECUTE grant to fire).
REVOKE ALL ON FUNCTION public._trg_client_delete_needs_settled() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public._trg_client_delete_needs_settled() TO service_role;

DO $post$
BEGIN
  IF md5((SELECT prosrc FROM pg_proc WHERE oid = 'public._trg_client_delete_needs_settled()'::regprocedure))
     <> '35dcf86b51aa9148df074f0e4976d64d' THEN
    RAISE EXCEPTION '_trg_client_delete_needs_settled body is not the tested 20270142 body';
  END IF;
END
$post$;

NOTIFY pgrst, 'reload schema';
