-- Undo for 20270217_plan_lock_open_settlement.sql (exact).
BEGIN;
SET LOCAL lock_timeout = '10s';

-- the guard: back to the 20270210 paperwork step
DO $g$
DECLARE
  r     record;
  v_def text;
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
  IF NOT FOUND OR position(v_new_pw in r.prosrc) = 0 THEN RETURN; END IF;
  v_def := pg_get_functiondef(r.oid);
  EXECUTE replace(v_def, r.prosrc, replace(r.prosrc, v_new_pw, v_old_pw));
END
$g$;
DROP FUNCTION IF EXISTS public._plan_lock_open_insert(text, jsonb);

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
    ELSE false END;
$function$;
REVOKE ALL ON FUNCTION public._plan_lock_paperwork_only(text, jsonb, jsonb) FROM PUBLIC, anon, authenticated;

-- the marker out of reconcile_vehicle_route (exactly the line 20270217 added)
DO $m$
DECLARE r record; v_line text;
BEGIN
  SELECT p.oid, p.prosrc INTO r FROM pg_proc p
   WHERE p.pronamespace = 'public'::regnamespace AND p.proname = 'reconcile_vehicle_route';
  IF NOT FOUND THEN RETURN; END IF;
  v_line := format(E'\n  IF COALESCE(current_setting(''app.plan_lock_open'', true), '''') = '''' THEN PERFORM set_config(''app.plan_lock_open'', %L, true); END IF;  -- plan lock: open RPC (20270210)', 'reconcile_vehicle_route');
  IF position(v_line in r.prosrc) = 0 THEN RETURN; END IF;
  EXECUTE replace(pg_get_functiondef(r.oid), r.prosrc, replace(r.prosrc, v_line, ''));
END
$m$;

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
    'enqueue_irn_request', 'claim_payment_reminder', 'settle_payment_reminder'
  ]::text[]);
$function$;
REVOKE ALL ON FUNCTION public.plan_lock_open_rpc(text) FROM PUBLIC, anon, authenticated;

COMMIT;
