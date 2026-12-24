-- ============================================================================
-- One GST invoice for one bill; payments take turns with the bills they pay
-- ============================================================================
--
-- GOES IN AFTER 20270262, 20270265, 20270272 and 20270274 (checked). With or without 20270277 and
-- 20270210, before or after them. It takes the bodies with 20270249 and 20270258 in as well; those two
-- want the body without this one and refuse on top of it (nothing changes). If one of them comes later:
-- undo this, apply it, apply this again.
--
-- 1. convert_sale_to_invoice looked whether the bill has an invoice without holding the bill. Two
--    calls at the same instant (a double tap, two people) both saw none, and the bill got two GST
--    invoices with two numbers. Now the bill is held first: the second call waits and answers with
--    the first one's invoice, as it does when it comes later. An edit or a void of the bill that was
--    running has finished before its amounts are copied.
-- 2. settle_client_payment: two payments of one customer at once each spread the money without
--    seeing the other. Now they take turns, on the lock a void and a delete take (20270274).
-- 3. The supplier's payments held the supplier first and then the bills; a delete or an edit of a
--    purchase holds the bill first and the supplier last, so the two locked each other out (one is
--    refused, nothing of it is written). All now take the bills by id, then the supplier.
-- 4. offset_supplier_credit_note held nothing: a note and a payment, or two notes, at once could pay
--    one bill twice over. It takes the same locks.
--
-- Not changed: anything one call on its own writes or answers (compared in the test). Two GST invoices
-- already made for one bill stay as they are. A purchase saved in the instant between the bills and
-- the supplier can still make one of the two be refused, as today. A customer's payment beside a
-- payment on one bill (settle_sale_payment) can still lock each other out: 20270237 ends that.
--
-- Each body must be the one this was written for, or the whole run stops. The check is the md5 of the
-- code without its comments and without the line 20270210 adds, so it is the same before and after
-- 20270210. Same signatures, owner, grants and settings (checked). Run twice, the second run changes
-- nothing. The one new function is not open to any login. No table, trigger or row changes.
--
-- Undo: supabase/tests/one_invoice_per_bill_undo.sql (exact; before the undo of 20270274)
-- Test: supabase/tests/one_invoice_per_bill_local.sh
-- ============================================================================

SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  r      record;
  v_oid  oid;
  v_n    int;
  v_at   int;
  v_src  text;
  v_code text;
  v_meta text;
BEGIN
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname IN ('edit_purchase', 'void_sale', 'delete_sale')
         AND position('same_document_waits (20270274)' IN prosrc) > 0) <> 3 THEN
    RAISE EXCEPTION 'apply 20270274 first; nothing changed';
  END IF;

  FOR r IN SELECT * FROM (VALUES
    (1, 'convert_sale_to_invoice', 'adda038cde9bf3def7ea6b3654b1bb86 80e8e5110122f4201e98f3c4544f14cd 0fc0b97d6a541f4c8766c7430eb9390b', '5f6115b4637598b4d61f3a24264ccc75 090174a441a52f047715afcdc9966a23 10b6dae02b7b5b31bfd68dc06abeaeff',
$was$  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id AND tenant_id = v_tenant_id LIMIT 1;
$was$,
$new$  -- one_invoice_per_bill (20270279): the bill's customer (and the one it is given to), in one order,
  -- then the bill, held until the end. A second call for this bill waits here, then finds the invoice
  -- the first one made and takes no number.
  PERFORM pg_advisory_xact_lock(c.k) FROM (
    SELECT DISTINCT hashtextextended('client:' || v_tenant_id || ':' || x.id, 0) AS k
      FROM (SELECT s."shopId" AS id FROM public.sales s WHERE s.id = p_sale_id AND s.tenant_id = v_tenant_id
            UNION ALL SELECT p_client_id) x
     WHERE x.id IS NOT NULL ORDER BY 1) c;
  SELECT * INTO v_sale FROM public.sales WHERE id = p_sale_id AND tenant_id = v_tenant_id LIMIT 1 FOR UPDATE;
$new$),
    (2, 'settle_client_payment', '6c744612e7474b62b01ae7625d48b72b', 'c86826b044fcc5a091db3ae68345f79c',
$was$  -- A resend of the same op id (desktop outbox, phone queue) records nothing
$was$,
$new$  -- one_invoice_per_bill (20270279): one payment of a customer at a time. The ticked bills below, and
  -- the spreading over the customer's bills, are read after a payment or a void that was running.
  PERFORM pg_advisory_xact_lock(hashtextextended('client:' || p_tenant_id || ':' || p_client_id, 0));

  -- A resend of the same op id (desktop outbox, phone queue) records nothing
$new$),
    (3, 'settle_supplier_payment', '7918cd531d33effc92bd833c4728b1ba', 'b3d9cf4f6498bc6842f65578a71d7adb',
$was$  -- Lock the supplier before anything reads their bills. Without this, two
$was$,
$new$  -- one_invoice_per_bill (20270279): the open bills first, then the supplier: the order a delete or an
  -- edit of a purchase takes them in.
  perform public._hold_supplier_bills(p_tenant_id, p_supplier_id, null);

  -- Lock the supplier before anything reads their bills. Without this, two
$new$),
    (4, 'settle_purchase_payment', '6605ff6702e84b8b1933586c8392a030 594415b7e4e435df5e0711441c4ae40b', 'f5ddc0a013abbf602b0eca48ff2c888b 6e3a4deca27d1455a6041089f127bc95',
$was$  -- Lock the supplier first: everything below moves its balance, and holding
$was$,
$new$  -- one_invoice_per_bill (20270279): the bill before the supplier: the order a delete or an edit of
  -- the purchase takes them in.
  perform 1 from public.purchases where id = p_purchase_id and tenant_id = p_tenant_id for update;

  -- Lock the supplier first: everything below moves its balance, and holding
$new$),
    (5, 'delete_supplier_payment', '2222c8cf949a69ee74539e3d03e90be3', '4cc3c55baf6e49833f62d574847e6aa4',
$was$  v_root    := v_self.id;
  v_cur_at  := v_self.created_at;
$was$,
$new$  -- one_invoice_per_bill (20270279): the bills this money is on, then the supplier, then the payment rows.
  PERFORM public._hold_supplier_bills(p_tenant_id, v_self.supplier_id, v_self.id);

  v_root    := v_self.id;
  v_cur_at  := v_self.created_at;
$new$),
    (6, 'edit_supplier_payment', '5a519df7aba72adf5aa2f551da90b0f0', '6c6f4dc752617577a0288fbd227f6221',
$was$  PERFORM public.delete_supplier_payment(p_tenant_id, p_payment_id);
$was$,
$new$  -- one_invoice_per_bill (20270279): every bill the delete or the new payment may touch, before the supplier.
  PERFORM public._hold_supplier_bills(p_tenant_id, v_supplier, p_payment_id);

  PERFORM public.delete_supplier_payment(p_tenant_id, p_payment_id);
$new$),
    (7, 'offset_supplier_credit_note', 'ca352ef84c916a742aa84a89dcc5afe9', '49c086889c8b43227e67603d2642124f',
$was$  -- How much of this note has already been offset. Derived from the allocation
$was$,
$new$  -- one_invoice_per_bill (20270279): the supplier's open bills and the supplier are held, so what is due
  -- on them, and what is left of this note, is read after a payment or another note that was running.
  PERFORM public._hold_supplier_bills(p_tenant_id, v_sup, NULL);

  -- How much of this note has already been offset. Derived from the allocation
$new$)
  ) f(n, fn, before, after, was, becomes) ORDER BY n LOOP
    SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n <> 1 THEN
      RAISE EXCEPTION '% has % versions here, not one; nothing changed', r.fn, v_n;
    END IF;
    SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)),
           md5(regexp_replace(regexp_replace(prosrc, E'\n *IF COALESCE\\(current_setting\\(''app\\.plan_lock_open''[^\n]*', '', 'g'), '--[^\n]*', '', 'g'))
      INTO v_src, v_meta, v_code FROM pg_proc WHERE oid = v_oid;
    v_at := array_position(string_to_array(r.after, ' '), v_code);
    IF v_at IS NOT NULL THEN
      RAISE NOTICE '%: already has it', r.fn;
      CONTINUE;
    END IF;
    v_at := array_position(string_to_array(r.before, ' '), v_code);
    IF v_at IS NULL OR length(v_src) - length(replace(v_src, r.was, '')) <> length(r.was) THEN
      RAISE EXCEPTION '% is not the body this was written for (%); nothing changed', r.fn, v_code;
    END IF;
    EXECUTE replace(pg_get_functiondef(v_oid), r.was, r.becomes);
    IF (SELECT prosrc FROM pg_proc WHERE oid = v_oid) <> replace(v_src, r.was, r.becomes) THEN
      RAISE EXCEPTION '%: more than the one part changed', r.fn;
    END IF;
    IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta THEN
      RAISE EXCEPTION '%: owner, grants, settings or signature changed', r.fn;
    END IF;
    RAISE NOTICE '%: held first', r.fn;
  END LOOP;
END
$patch$;

-- The supplier's open credit bills, and the bills a payment (with its slices) is on, by id; then the
-- supplier. For the payment functions only.
CREATE OR REPLACE FUNCTION public._hold_supplier_bills(p_tenant uuid, p_supplier text, p_payment text)
RETURNS void LANGUAGE plpgsql SET search_path = '' AS $f$
DECLARE
  -- 'SUPP-1-2-APP0' -> 'SUPP-1': every slice of one payment starts with it
  v_family text := regexp_replace(regexp_replace(p_payment, '-APP[0-9]+$', ''), '-[0-9]+$', '');
BEGIN
  PERFORM 1 FROM public.purchases p
   WHERE p.tenant_id = p_tenant
     AND ((p.supplier_id = p_supplier AND p.deleted_at IS NULL
           AND upper(COALESCE(p.payment_type, '')) IN ('CREDIT', 'UDHAAR', 'POST-CAPITAL')
           AND p.total_amount - COALESCE(p.paid_amount, 0) > 0.005)
       OR p.id IN (SELECT sp.purchase_id FROM public.supplier_payments sp
                    WHERE sp.tenant_id = p_tenant AND sp.supplier_id = p_supplier AND sp.deleted_at IS NULL
                      AND left(sp.id, length(v_family)) = v_family))
   ORDER BY p.id COLLATE "C" FOR UPDATE;
  PERFORM 1 FROM public.suppliers WHERE id = p_supplier AND tenant_id = p_tenant FOR UPDATE;
END $f$;
REVOKE ALL ON FUNCTION public._hold_supplier_bills(uuid, text, text) FROM PUBLIC, anon, authenticated;

NOTIFY pgrst, 'reload schema';
