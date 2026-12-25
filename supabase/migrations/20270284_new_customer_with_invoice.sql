-- ============================================================================
-- A new customer is added together with the GST invoice, or not at all
-- ============================================================================
--
-- GOES IN AFTER 20270282 (checked). Before the apps' part: they work with and without it.
--
-- "Issue GST invoice" for a customer who is not in the list yet: the apps added the customer first, then
-- asked for the invoice. When the invoice was refused the customer was left over, and an app cannot take
-- them out again safely: a bill may have been made for them meanwhile on another screen. When an answer
-- got lost, the next try added a second one.
--
-- convert_sale_to_invoice adds the customer itself now, when p_client_id is an id that does not exist yet
-- and a name comes with it: after every refusal it knows, and in the same transaction as the invoice. So
-- a refused invoice leaves nobody, nobody sees the customer before the invoice is there, and the same id
-- sent again adds nobody. Until now such an id was refused by the key invoices_client_id_fkey.
--
-- The customer named on a GST invoice is a live customer of the bill's shop. A deleted one is refused with
-- a sentence (until now the invoice was made); so is an id with no name that is not in the list. No number
-- is taken. A bill that has its GST invoice already answers with it, as before.
--
-- An empty or blank id is no customer: the invoice is made from the name and GSTIN in the call and nobody
-- is added, as with no id at all (until now an empty id was refused by the key).
--
-- For apps already in use nothing else changes: they send the id of a customer in their list, or none.
-- The customer goes into the bill's own shop. No signature, grant or setting changes; one place, checked
-- by the md5 of the code without comments, without the line of 20270210 and without the part of 20270282.
-- Run twice, the second run changes nothing.
--
-- Undo: supabase/tests/new_customer_with_invoice_undo.sql (exact; before the undo of 20270282)
-- Test: supabase/tests/new_customer_with_invoice_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  v_282  text :=
$b282$  -- no_invoice_for_dead_bill (20270282): read with the bill held, so a void or a delete that was running
  -- has finished. No number is taken.
  IF v_sale.deleted_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'BILL_IS_DELETED',
      MESSAGE = 'This bill was deleted, so a GST invoice cannot be made for it.';
  END IF;
  IF v_sale.voided_at IS NOT NULL THEN
    RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'BILL_IS_VOIDED',
      MESSAGE = 'This bill was voided, so a GST invoice cannot be made for it.';
  END IF;
$b282$;
  v_mark text := 'new_customer_with_invoice (20270284)';
  r      record;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_code text;
  v_meta text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'convert_sale_to_invoice'
                  AND position('no_invoice_for_dead_bill (20270282)' IN prosrc) > 0) THEN
    RAISE EXCEPTION 'apply 20270282 first; nothing changed';
  END IF;
  FOR r IN SELECT * FROM (VALUES
    ('convert_sale_to_invoice', '5f6115b4637598b4d61f3a24264ccc75 090174a441a52f047715afcdc9966a23 10b6dae02b7b5b31bfd68dc06abeaeff',
$was$  v_fy       := public.current_indian_fy();
$was$,
$new$  -- new_customer_with_invoice (20270284): a customer the shop does not have yet is added here, with the
  -- invoice or not at all. An id that is there already adds nobody. An empty id is no customer.
  IF btrim(p_client_id) = '' THEN p_client_id := NULL; END IF;
  IF p_client_id IS NOT NULL AND btrim(COALESCE(p_client_name, '')) <> '' THEN
    INSERT INTO public.clients (id, tenant_id, name, phone, address, gst_no, gstin, state, outstanding_balance)
    VALUES (p_client_id, v_tenant_id, btrim(p_client_name), NULLIF(btrim(p_phone), ''), NULLIF(btrim(p_address), ''),
            upper(btrim(p_gstin)), upper(btrim(p_gstin)), NULLIF(btrim(p_place_of_supply), ''), 0)
    ON CONFLICT (id) DO NOTHING;
  END IF;
  -- The customer named is a live customer of the bill's shop, and is held until the end.
  IF p_client_id IS NOT NULL THEN
    PERFORM 1 FROM public.clients c WHERE c.id = p_client_id AND c.tenant_id = v_tenant_id AND c.deleted_at IS NULL FOR NO KEY UPDATE;
    IF NOT FOUND THEN
      IF EXISTS (SELECT 1 FROM public.clients c WHERE c.id = p_client_id AND c.tenant_id = v_tenant_id) THEN
        RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'CUSTOMER_IS_DELETED',
          MESSAGE = 'This customer was deleted, so a GST invoice cannot be made for them.';
      END IF;
      RAISE EXCEPTION USING ERRCODE = '22023', HINT = 'CUSTOMER_NOT_FOUND',
        MESSAGE = 'This customer is not in the shop''s list, so a GST invoice cannot be made for them.';
    END IF;
  END IF;
  v_fy       := public.current_indian_fy();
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
    v_code := md5(regexp_replace(regexp_replace(replace(v_src, v_282, ''), E'\n *IF COALESCE\\(current_setting\\(''app\\.plan_lock_open''[^\n]*', '', 'g'), '--[^\n]*', '', 'g'));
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
    RAISE NOTICE '%: adds the customer with the invoice', r.fn;
  END LOOP;
END
$patch$;

NOTIFY pgrst, 'reload schema';
