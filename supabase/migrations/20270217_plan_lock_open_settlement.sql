-- "Plan ended" lock: what stays open, as the screens now do (Director,
-- 17 Dec 2026). Settling what was already taken stays open; new business
-- does not.
--
--   open RPC (marker, as 20270210):
--     reconcile_vehicle_route   End trip: returns the unsold stock of a trip
--                               already dispatched, records the cash
--   paperwork (an UPDATE that changes only these columns):
--     kot_tickets   status                  KDS: an existing ticket moves along
--     route_stops   status, visited_at, notes, cash_collected,
--                   items_delivered         the driver's outcome for a stop
--     (invoices delivery_status / failed_delivery_reason / vehicle_route_id /
--      delivery_proof were paperwork already in 20270210)
--   open INSERT (a loan EMI: paying what is owed, like a supplier payment):
--     account_transactions  ref_type LOAN_EMI, direction OUT, ref_id an
--                           active LOAN account of the same shop
--     expenses              the EMI's interest line: category Interest, note
--                           'Loan interest · <loan>', and the EMI row for that
--                           loan on that date is already there
--   till_exception_resolve (Till bills: resolve / review note) writes only
--   till intake records, which never carry the guard: nothing to change.
--
-- Still locked (unchanged): new KOT, new sales return, account transfer,
-- van load / unload, a new order stage, everything else 20270210 locks.
--
-- Web writes are never refused by the server (the web sends no live
-- header): they are accepted and flagged. This file decides what is NOT
-- flagged; the gate on each screen is what stops an entry on the web.
-- Undo: supabase/tests/plan_lock_open_settlement_undo.sql (exact; run it before
-- the 20270210 undo).

BEGIN;
SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.plan_lock_open_rpc(p_name text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path TO 'public'
AS $function$
  SELECT p_name = ANY (ARRAY[
    'settle_client_payment', 'settle_sale_payment', 'edit_client_payment', 'delete_client_payment',
    'settle_supplier_payment', 'settle_purchase_payment', 'edit_supplier_payment', 'delete_supplier_payment',
    'offset_supplier_credit_note', 'reconcile_purchase_money',
    'sync_client_outstanding_balance', 'recompute_client_outstanding',
    'enqueue_irn_request', 'claim_payment_reminder', 'settle_payment_reminder',
    -- 20270217: end trip returns unsold stock of a trip already dispatched
    'reconcile_vehicle_route'
  ]::text[]);
$function$;
REVOKE ALL ON FUNCTION public.plan_lock_open_rpc(text) FROM PUBLIC, anon, authenticated;

-- The same marker step as 20270210 (idempotent): marks reconcile_vehicle_route.
DO $mk$
DECLARE
  r      record;
  v_def  text;
  v_src  text;
  v_new  text;
  v_pos  int;
  v_line text;
  v_old  text;
  v_skip text[] := ARRAY[]::text[];
BEGIN
  FOR r IN
    SELECT p.oid, p.proname, p.prosrc
      FROM pg_proc p JOIN pg_language l ON l.oid = p.prolang
     WHERE p.pronamespace = 'public'::regnamespace AND l.lanname = 'plpgsql'
       AND public.plan_lock_open_rpc(p.proname)
  LOOP
    -- Set only when empty: the OUTERMOST open RPC names the request, so an
    -- open RPC calling another (edit_supplier_payment -> settle_supplier_
    -- payment) stays open (Tester N3).
    v_line := format(E'\n  IF COALESCE(current_setting(''app.plan_lock_open'', true), '''') = '''' THEN PERFORM set_config(''app.plan_lock_open'', %L, true); END IF;  -- plan lock: open RPC (20270210)', r.proname);
    -- The earlier, always-set form of the marker (an older run of this file):
    -- upgraded in place to the set-only-when-empty form above, nothing else
    -- in the body changes. The undo removes either form exactly.
    v_old  := format(E'\n  PERFORM set_config(''app.plan_lock_open'', %L, true);  -- plan lock: open RPC (20270210)', r.proname);
    IF position(v_line in r.prosrc) > 0 THEN
      CONTINUE;  -- already marked, current form
    END IF;
    IF position(v_old in r.prosrc) > 0 THEN
      IF (length(r.prosrc) - length(replace(r.prosrc, v_old, ''))) / length(v_old) <> 1 THEN
        RAISE EXCEPTION 'plan lock: old marker of % found more than once', r.proname;
      END IF;
      v_src := r.prosrc;
      v_new := replace(v_src, v_old, v_line);
      v_def := pg_get_functiondef(r.oid);
      IF (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
        RAISE EXCEPTION 'plan lock: body of % not found exactly once in its definition', r.proname;
      END IF;
      EXECUTE replace(v_def, v_src, v_new);
      CONTINUE;
    END IF;
    IF position('app.plan_lock_open' in r.prosrc) > 0 THEN
      RAISE EXCEPTION 'plan lock: % mentions app.plan_lock_open in an unknown form; not changed', r.proname;
    END IF;
    -- the first BEGIN keyword of the body (after an optional DECLARE section)
    v_pos := (SELECT m.pos FROM (
                SELECT (regexp_instr(r.prosrc, '\mbegin\M', 1, 1, 1, 'i')) AS pos) m);
    IF v_pos IS NULL OR v_pos = 0
       OR regexp_replace(left(r.prosrc, v_pos - 1), '\s', '', 'g') !~* '^(--[^\n]*)*(declare.*)?begin$' THEN
      RAISE EXCEPTION 'plan lock: cannot place the open marker in %.%', 'public', r.proname;
    END IF;
    v_src := r.prosrc;
    v_new := left(v_src, v_pos - 1) || v_line || substr(v_src, v_pos);
    v_def := pg_get_functiondef(r.oid);
    IF (length(v_def) - length(replace(v_def, v_src, ''))) / length(v_src) <> 1 THEN
      RAISE EXCEPTION 'plan lock: body of % not found exactly once in its definition', r.proname;
    END IF;
    EXECUTE replace(v_def, v_src, v_new);
  END LOOP;
  SELECT array_agg(n) INTO v_skip FROM unnest(ARRAY[
    'settle_client_payment', 'settle_sale_payment', 'edit_client_payment', 'delete_client_payment',
    'settle_supplier_payment', 'settle_purchase_payment', 'edit_supplier_payment', 'delete_supplier_payment',
    'offset_supplier_credit_note', 'reconcile_purchase_money',
    'sync_client_outstanding_balance', 'recompute_client_outstanding',
    'enqueue_irn_request', 'claim_payment_reminder', 'settle_payment_reminder',
    'reconcile_vehicle_route']) n
   WHERE NOT EXISTS (SELECT 1 FROM pg_proc p WHERE p.pronamespace = 'public'::regnamespace AND p.proname = n
                       AND position('app.plan_lock_open' in p.prosrc) > 0);
  IF v_skip IS NOT NULL THEN
    RAISE NOTICE 'plan lock: open RPCs not found (nothing to mark): %', v_skip;
  END IF;
END
$mk$;

CREATE OR REPLACE FUNCTION public._plan_lock_paperwork_only(p_table text, p_old jsonb, p_new jsonb)
RETURNS boolean
LANGUAGE sql
IMMUTABLE
SET search_path TO 'public'
AS $function$
  SELECT CASE p_table
    WHEN 'invoices' THEN
      NOT EXISTS (SELECT 1 FROM jsonb_each(p_new) n
                   WHERE n.value IS DISTINCT FROM p_old->n.key
                     AND n.key <> ALL (ARRAY['vehicle_no','transport','eway_no','irn','signed_qr','ack_no','ack_date',
                                             'irn_status','delivery_required','delivery_status','delivery_address',
                                             'delivery_date','delivery_notes','delivery_proof','failed_delivery_reason',
                                             'delivery_zone','vehicle_route_id','paid_amount','payment_status','status',
                                             'updated_at']))
      AND upper(coalesce(p_new->>'status', '')) NOT IN ('CANCELLED', 'CANCELED', 'VOID', 'VOIDED')
      -- a DRAFT issued now is a new invoice, not paperwork (Tester N5a)
      AND NOT (upper(btrim(coalesce(p_old->>'status', ''))) = 'DRAFT'
               AND upper(btrim(coalesce(p_new->>'status', ''))) <> 'DRAFT')
    WHEN 'estimates' THEN
      NOT EXISTS (SELECT 1 FROM jsonb_each(p_new) n
                   WHERE n.value IS DISTINCT FROM p_old->n.key
                     AND n.key <> ALL (ARRAY['status','updated_at']))
      AND upper(coalesce(p_new->>'status', '')) IN ('DRAFT', 'SENT', 'ACCEPTED', 'REJECTED')
    -- 20270217: the kitchen moving an existing ticket along (KDS)
    WHEN 'kot_tickets' THEN
      NOT EXISTS (SELECT 1 FROM jsonb_each(p_new) n
                   WHERE n.value IS DISTINCT FROM p_old->n.key
                     AND n.key <> ALL (ARRAY['status','updated_at']))
    -- 20270217: a driver's outcome for a stop of an existing route (delivered,
    -- no sale, failed, closed at end of trip), with the cash and a note
    WHEN 'route_stops' THEN
      NOT EXISTS (SELECT 1 FROM jsonb_each(p_new) n
                   WHERE n.value IS DISTINCT FROM p_old->n.key
                     AND n.key <> ALL (ARRAY['status','visited_at','notes','cash_collected','items_delivered','updated_at']))
      AND p_old->>'deleted_at' IS NULL AND p_new->>'deleted_at' IS NULL
    ELSE false END;
$function$;
REVOKE ALL ON FUNCTION public._plan_lock_paperwork_only(text, jsonb, jsonb) FROM PUBLIC, anon, authenticated;

-- A loan EMI row, and its interest expense line. Only ever used for INSERT.
-- Kept narrow (Tester, 17 Dec): anything that does not match exactly falls
-- back to the normal rule (refused live / flagged).
--  EMI: amount > 0; ref_id is a live LOAN account of this shop; the money
--       leaves a live account of the SAME shop (RLS already pins tenant_id to
--       the caller's shop) that is not the loan itself.
--  Interest: the loan name is compared exactly (no LIKE, so % and _ in a
--       name cannot widen it); the amount must equal the "int Rs X" the EMI
--       row carries and be <= the EMI amount; at most one interest row per
--       EMI (rows already there for that shop, date and exact note must be
--       fewer than the matching EMI rows). The expense has no column that
--       carries the EMI id, so date + loan + exact note is the link.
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
REVOKE ALL ON FUNCTION public._plan_lock_open_insert(text, jsonb) FROM PUBLIC, anon, authenticated;

-- The guard: the paperwork step also covers kot_tickets and route_stops, and
-- an open INSERT (above) is allowed and not flagged. Two lines change; the
-- rest of the guard is kept exactly. Stops if the guard is not as expected.
DO $g$
DECLARE
  r     record;
  v_def text;
  v_new text;
  v_old_pw  constant text := $o$  IF TG_OP = 'UPDATE' AND TG_TABLE_NAME IN ('invoices', 'estimates')
     AND public._plan_lock_paperwork_only(TG_TABLE_NAME, to_jsonb(OLD), to_jsonb(NEW)) THEN
    RETURN NEW;
  END IF;$o$;
  v_new_pw  constant text := $o$  IF TG_OP = 'UPDATE' AND TG_TABLE_NAME IN ('invoices', 'estimates', 'kot_tickets', 'route_stops')
     AND public._plan_lock_paperwork_only(TG_TABLE_NAME, to_jsonb(OLD), to_jsonb(NEW)) THEN
    RETURN NEW;
  END IF;
  -- 20270217: a loan EMI (paying what is owed) is open
  IF TG_OP = 'INSERT' AND TG_TABLE_NAME IN ('account_transactions', 'expenses')
     AND public._plan_lock_open_insert(TG_TABLE_NAME, to_jsonb(NEW)) THEN
    RETURN NEW;
  END IF;$o$;
BEGIN
  SELECT p.oid, p.prosrc INTO r FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = '_plan_lock_guard';
  IF NOT FOUND THEN RAISE EXCEPTION '20270217: _plan_lock_guard not found (apply 20270210 first)'; END IF;
  IF position(v_new_pw in r.prosrc) > 0 THEN RETURN; END IF;  -- already applied
  IF (length(r.prosrc) - length(replace(r.prosrc, v_old_pw, ''))) / length(v_old_pw) <> 1 THEN
    RAISE EXCEPTION '20270217: the paperwork step of _plan_lock_guard is not as expected; not changed';
  END IF;
  v_new := replace(r.prosrc, v_old_pw, v_new_pw);
  v_def := pg_get_functiondef(r.oid);
  IF (length(v_def) - length(replace(v_def, r.prosrc, ''))) / length(r.prosrc) <> 1 THEN
    RAISE EXCEPTION '20270217: body of _plan_lock_guard not found exactly once in its definition';
  END IF;
  EXECUTE replace(v_def, r.prosrc, v_new);
END
$g$;

COMMIT;
