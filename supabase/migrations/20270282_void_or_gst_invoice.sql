-- ============================================================================
-- A bill is voided, or it has a GST invoice: never both
-- ============================================================================
--
-- GOES IN AFTER 20270274 AND 20270279 (checked): it stands on the bill being held in both functions.
-- 20270232 and 20270237 can go in before it or after it: they change other lines of void_sale.
--
-- 1. convert_sale_to_invoice did not look whether the bill still stands, so a GST invoice, with a
--    number out of the shop's series, could be made for a voided or deleted bill. Refused now, before
--    a number is taken, SQLSTATE 22023:
--      "This bill was voided, so a GST invoice cannot be made for it."    hint BILL_IS_VOIDED
--      "This bill was deleted, so a GST invoice cannot be made for it."   hint BILL_IS_DELETED
--    Also when the bill already has an invoice. A bill that was put back can be converted.
-- 2. void_sale went through on a bill with a GST invoice made on purpose, and left the invoice standing
--    without its bill; edit_sale and delete_sale refuse such a bill. void_sale refuses it now, P0001:
--      "This bill has GST invoice N. Cancel the invoice first, then the bill can be voided."
--                                                                       hint BILL_IS_GST_INVOICE
--    till_void_sale calls void_sale: it answers refused with this sentence and files it, as it does
--    every other refusal. Not counted: the automatic invoice ('INV-' || bill, cancelled with its bill
--    by 20270178 as before), a cancelled invoice, a deleted one. A bill voided already: as before.
--
-- At once, whichever has the bill first wins and the other is refused.
--
-- Not changed: everything else in both; delete_sale, which asks its own question first; the rows there.
-- One place of each function, checked by the md5 of its code without comments and without the line of
-- 20270210. Same signatures, owner, grants and settings (checked). Run twice, the second run changes
-- nothing.
--
-- Undo: supabase/tests/void_or_gst_invoice_undo.sql (exact; before the undo of 20270279 and 20270274)
-- Test: supabase/tests/void_or_gst_invoice_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  v_mark text := 'void_or_gst_invoice (20270282)';
  r      record;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_code text;
  v_meta text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'convert_sale_to_invoice'
                  AND position('one_invoice_per_bill (20270279)' IN prosrc) > 0) THEN
    RAISE EXCEPTION 'apply 20270279 first; nothing changed';
  END IF;
  FOR r IN SELECT * FROM (VALUES
    ('convert_sale_to_invoice', '5f6115b4637598b4d61f3a24264ccc75 090174a441a52f047715afcdc9966a23 10b6dae02b7b5b31bfd68dc06abeaeff',
$was$  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found for tenant %', p_sale_id, v_tenant_id; END IF;
$was$,
$new$  IF NOT FOUND THEN RAISE EXCEPTION 'Sale % not found for tenant %', p_sale_id, v_tenant_id; END IF;
  -- void_or_gst_invoice (20270282): read with the bill held, so a void or a delete that was running
  -- has finished. No number is taken.
  IF v_sale.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'BILL_IS_DELETED',
      MESSAGE = 'This bill was deleted, so a GST invoice cannot be made for it.';
  END IF;
  IF v_sale.voided_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'BILL_IS_VOIDED',
      MESSAGE = 'This bill was voided, so a GST invoice cannot be made for it.';
  END IF;
$new$),
    ('void_sale', '3bb1791e7cd0120fd2e208db548541c1 0ac92deb20f1a472ee283d070ee89d7e e8827d2380318b3a57ba18aae18f429f',
$was$  SELECT * INTO v_sale FROM public.sales WHERE id = v_sale.id FOR NO KEY UPDATE;
  IF v_sale.voided_at IS NOT NULL THEN RETURN; END IF;
$was$,
$new$  SELECT * INTO v_sale FROM public.sales WHERE id = v_sale.id FOR NO KEY UPDATE;
  IF v_sale.voided_at IS NOT NULL THEN RETURN; END IF;
  -- void_or_gst_invoice (20270282): asked with the bill held, so an invoice that was being made for it
  -- is seen. The automatic invoice 'INV-' || bill is not one: it is cancelled with the bill.
  DECLARE v_no text; BEGIN
    SELECT COALESCE(i.invoice_number, i.id) INTO v_no FROM public.invoices i
     WHERE i.tenant_id = v_sale.tenant_id AND i.deleted_at IS NULL
       AND (i.sale_id = v_sale.id OR i.id = v_sale.invoice_id) AND i.id <> 'INV-' || v_sale.id
       AND upper(COALESCE(i.status, '')) NOT IN ('CANCELLED', 'VOID', 'VOIDED')
     ORDER BY i.created_at NULLS LAST, i.id LIMIT 1;
    IF v_no IS NOT NULL THEN
      RAISE EXCEPTION USING ERRCODE = 'P0001', HINT = 'BILL_IS_GST_INVOICE',
        MESSAGE = format('This bill has GST invoice %s. Cancel the invoice first, then the bill can be voided.', v_no);
    END IF;
  END;
$new$)) x(fn, bodies, was, new)
  LOOP
    SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n <> 1 THEN
      RAISE EXCEPTION '% has % versions here, not one; nothing changed', r.fn, v_n;
    END IF;
    SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) INTO v_src, v_meta FROM pg_proc WHERE oid = v_oid;
    IF position(v_mark IN v_src) > 0 THEN
      RAISE NOTICE '%: already has it', r.fn;
      CONTINUE;
    END IF;
    v_code := md5(regexp_replace(regexp_replace(v_src, E'\n *IF COALESCE\\(current_setting\\(''app\\.plan_lock_open''[^\n]*', '', 'g'), '--[^\n]*', '', 'g'));
    IF NOT v_code = ANY (string_to_array(r.bodies, ' ')) OR length(v_src) - length(replace(v_src, r.was, '')) <> length(r.was) THEN
      RAISE EXCEPTION '% is not the body this was written for (%); nothing changed', r.fn, v_code;
    END IF;
    EXECUTE replace(pg_get_functiondef(v_oid), r.was, r.new);
    IF (SELECT prosrc FROM pg_proc WHERE oid = v_oid) <> replace(v_src, r.was, r.new) THEN
      RAISE EXCEPTION '%: more than the one part changed', r.fn;
    END IF;
    IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta THEN
      RAISE EXCEPTION '%: owner, grants, settings or signature changed', r.fn;
    END IF;
    RAISE NOTICE '%: refuses', r.fn;
  END LOOP;
END
$patch$;

NOTIFY pgrst, 'reload schema';
