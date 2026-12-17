-- ==============================================================
-- 20270222  "Plan ended" lock: the loan EMI door opens by marker
-- ==============================================================
-- 20270217 opened a loan EMI on a locked shop by matching row content (an
-- account_transactions LOAN_EMI row, and an Interest expense whose note and
-- amount matched it). Since 20270220 (PR 391) an EMI is paid only by
-- pay_loan_emi and undone only by reverse_loan_emi; both set the
-- transaction-local marker app.loan_emi = 'on' around their writes, and
-- trg_loan_emi_guard refuses those rows from anywhere else.
--
-- So the door becomes: a write to account_transactions or expenses is open
-- when the request is rpc/pay_loan_emi or rpc/reverse_loan_emi AND the marker
-- is on. Insert, update and delete (the undo deletes). The row-content rules
-- (_plan_lock_open_insert) are dropped: nothing else is open by content any
-- more (an EMI row written straight from a client is refused by 20270220's
-- guard anyway, and with no marker it is locked here as before). The loan
-- must be live: pay_loan_emi only pays an account with deleted_at IS NULL.
--
-- NEEDS 20270220 (PR 391) FIRST: stops if pay_loan_emi / reverse_loan_emi
-- are not there. Lands after 391.
-- Atomic: one DO statement. Re-running is a no-op.
-- Undo: supabase/tests/plan_lock_emi_marker_door_undo.sql (exact; run it
-- before the 20270217 undo).

DO $m$
DECLARE
  r      record;
  v_def  text;
  v_old  constant text := $o$  -- 20270217: a loan EMI (paying what is owed) is open
  IF TG_OP = 'INSERT' AND TG_TABLE_NAME IN ('account_transactions', 'expenses')
     AND public._plan_lock_open_insert(TG_TABLE_NAME, to_jsonb(NEW)) THEN
    RETURN NEW;
  END IF;$o$;
  v_new  constant text := $o$  -- 20270222: a loan EMI (paying what is owed) and its undo are open, only
  -- inside pay_loan_emi / reverse_loan_emi (the app.loan_emi marker they set)
  IF TG_TABLE_NAME IN ('account_transactions', 'expenses')
     AND v_rpc IN ('pay_loan_emi', 'reverse_loan_emi')
     AND COALESCE(current_setting('app.loan_emi', true), '') = 'on' THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;$o$;
BEGIN
  PERFORM set_config('lock_timeout', '10s', true);
  IF to_regprocedure('public.pay_loan_emi(text,text,text,numeric,date,text)') IS NULL
     OR to_regprocedure('public.reverse_loan_emi(text,text)') IS NULL THEN
    RAISE EXCEPTION '20270222: apply 20270220 (pay_loan_emi / reverse_loan_emi) first';
  END IF;
  SELECT p.oid, p.prosrc INTO r FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = '_plan_lock_guard';
  IF NOT FOUND THEN RAISE EXCEPTION '20270222: _plan_lock_guard not found (apply 20270210 first)'; END IF;
  IF position(v_new in r.prosrc) > 0 THEN RETURN; END IF;  -- already applied
  IF (length(r.prosrc) - length(replace(r.prosrc, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION '20270222: the 20270217 EMI step of _plan_lock_guard is not as expected; not changed';
  END IF;
  v_def := pg_get_functiondef(r.oid);
  IF (length(v_def) - length(replace(v_def, r.prosrc, ''))) / length(r.prosrc) <> 1 THEN
    RAISE EXCEPTION '20270222: body of _plan_lock_guard not found exactly once in its definition';
  END IF;
  EXECUTE replace(v_def, r.prosrc, replace(r.prosrc, v_old, v_new));
  DROP FUNCTION public._plan_lock_open_insert(text, jsonb);

  -- self-check
  SELECT p.prosrc INTO v_def FROM pg_proc p WHERE p.oid = r.oid;
  IF position(v_new in v_def) = 0 OR position('_plan_lock_open_insert' in v_def) > 0 THEN
    RAISE EXCEPTION '20270222 self-check: the guard is not the new body';
  END IF;
END
$m$;
