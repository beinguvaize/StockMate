-- Undo for 20270222_plan_lock_emi_marker_door.sql (exact): the 20270217
-- row-content EMI door and its helper come back. One statement.

DO $u$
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
  SELECT p.oid, p.prosrc INTO r FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = '_plan_lock_guard';
  IF NOT FOUND OR position(v_new in r.prosrc) = 0 THEN RETURN; END IF;  -- not applied
  EXECUTE $h$
CREATE OR REPLACE FUNCTION public._plan_lock_open_insert(p_table text, p_new jsonb)
RETURNS boolean
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'public'
AS $function$
  SELECT CASE p_table
    WHEN 'account_transactions' THEN
      upper(coalesce(p_new->>'ref_type', '')) = 'LOAN_EMI'
      AND upper(coalesce(p_new->>'direction', '')) = 'OUT'
      AND coalesce(p_new->>'amount', '') ~ '^[0-9]+(\.[0-9]+)?$'
      AND (p_new->>'amount')::numeric > 0
      AND coalesce(p_new->>'account_id', '') <> coalesce(p_new->>'ref_id', '')
      AND EXISTS (SELECT 1 FROM public.accounts a
                   WHERE a.id::text = p_new->>'ref_id' AND a.tenant_id::text = p_new->>'tenant_id'
                     AND upper(coalesce(a.type, '')) = 'LOAN' AND a.deleted_at IS NULL)
      AND EXISTS (SELECT 1 FROM public.accounts s
                   WHERE s.id::text = p_new->>'account_id' AND s.tenant_id::text = p_new->>'tenant_id'
                     AND upper(coalesce(s.type, '')) <> 'LOAN' AND s.deleted_at IS NULL)
    WHEN 'expenses' THEN
      coalesce(p_new->>'category', '') = 'Interest'
      AND left(coalesce(p_new->>'note', ''), length('Loan interest · ')) = 'Loan interest · '
      AND coalesce(p_new->>'amount', '') ~ '^[0-9]+(\.[0-9]+)?$'
      AND (p_new->>'amount')::numeric > 0
      AND (
        -- EMI rows this interest line may belong to: same shop, same day,
        -- the loan named exactly, the interest in its note equal to this amount
        SELECT count(*) FROM public.account_transactions t
          JOIN public.accounts l ON l.id = t.ref_id AND l.tenant_id = t.tenant_id
                                AND upper(coalesce(l.type, '')) = 'LOAN'
         WHERE t.tenant_id::text = p_new->>'tenant_id'
           AND upper(coalesce(t.ref_type, '')) = 'LOAN_EMI'
           AND upper(coalesce(t.direction, '')) = 'OUT'
           AND t.date::text = p_new->>'date'
           AND 'Loan interest · ' || l.name = p_new->>'note'
           AND left(t.note, length('Loan payment · ' || l.name || ' (int ₹'))
                 = 'Loan payment · ' || l.name || ' (int ₹'
           AND substring(t.note from length('Loan payment · ' || l.name || ' (int ₹') + 1)
                 ~ ('^' || replace((p_new->>'amount')::numeric::text, '.', '\.') || '(\.0+)? \+ prin ')
           AND (p_new->>'amount')::numeric <= t.amount
      ) > (
        -- interest lines already booked for those EMIs
        SELECT count(*) FROM public.expenses e
         WHERE e.tenant_id::text = p_new->>'tenant_id'
           AND e.category = 'Interest'
           AND e.date::text = p_new->>'date'
           AND e.note = p_new->>'note'
           AND e.deleted_at IS NULL
      )
    ELSE false END;
$function$;
  $h$;
  REVOKE ALL ON FUNCTION public._plan_lock_open_insert(text, jsonb) FROM PUBLIC, anon, authenticated;
  v_def := pg_get_functiondef(r.oid);
  EXECUTE replace(v_def, r.prosrc, replace(r.prosrc, v_new, v_old));
END
$u$;
