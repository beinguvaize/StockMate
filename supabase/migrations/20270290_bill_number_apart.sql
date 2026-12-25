-- ============================================================================
-- Two bills of one supplier are two bills
-- ============================================================================
-- HOLD: not to be applied before the owner's word.
--
-- A purchase bill is one row per item, and purchases_assign_bill_id puts a new row on the last bill of
-- the same supplier, date and payment type made within ten minutes. It never looked at the bill number,
-- so two bills entered one after the other became one.
--
-- Now the bill number has to be the same too, without regard to spaces around it or capitals:
--   both have a number   the same one joins, another one is another bill
--   neither has one      joined within ten minutes, as before: nothing sent tells such bills apart
--   only one has one     two bills
--
-- No row is changed: bills that were joined before this file stay joined. A restore is left alone
-- (is_restoring), and a row that names its bill keeps it, both as before.
--
-- Place: any. No other migration changes this function. process_purchase is not touched.
--
-- Run twice: the same result. Undo: supabase/tests/bill_number_apart_undo.sql
-- Test: supabase/tests/bill_number_apart_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

DO $guard$
DECLARE v_md5 text;
BEGIN
  SELECT md5(prosrc) INTO v_md5 FROM pg_proc WHERE oid = to_regprocedure('public.purchases_assign_bill_id()');
  IF v_md5 IS NULL OR v_md5 NOT IN ('6010e3939d567e2959c1b59d456f10c4', '858ac83a0a86aaf849567be33681f750') THEN
    RAISE EXCEPTION 'purchases_assign_bill_id is not the body this was written for (%); nothing changed', v_md5;
  END IF;
END
$guard$;

CREATE OR REPLACE FUNCTION public.purchases_assign_bill_id()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE v_bill text;
BEGIN
  -- A restore puts back exactly what was saved. This trigger would
  -- re-post, re-derive or rewrite it, so it stands aside while one runs.
  IF public.is_restoring() THEN
    IF TG_OP = 'DELETE' THEN RETURN OLD; END IF;
    RETURN NEW;
  END IF;

  IF NEW.bill_id IS NOT NULL THEN
    RETURN NEW;
  END IF;

  SELECT p.bill_id INTO v_bill
  FROM public.purchases p
  WHERE p.tenant_id = NEW.tenant_id
    AND p.deleted_at IS NULL
    AND p.bill_id IS NOT NULL
    AND p.supplier_id IS NOT DISTINCT FROM NEW.supplier_id
    AND p.date = NEW.date
    AND UPPER(COALESCE(p.payment_type,'')) = UPPER(COALESCE(NEW.payment_type,''))
    AND UPPER(BTRIM(COALESCE(p.bill_no,''))) = UPPER(BTRIM(COALESCE(NEW.bill_no,'')))   -- 20270290
    AND p.created_at >= COALESCE(NEW.created_at, now()) - interval '10 minutes'
  ORDER BY p.created_at DESC
  LIMIT 1;

  -- No open burst to join: this row starts its own bill and names it.
  NEW.bill_id := COALESCE(v_bill, NEW.id);
  RETURN NEW;
END $function$;
