-- Undo of 20270279_one_invoice_per_bill.sql: the seven bodies as they were, exactly. Before the undo
-- of 20270274 (same_document_waits_undo.sql). Run twice, the second run changes nothing.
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
    v_at := array_position(string_to_array(r.before, ' '), v_code);
    IF v_at IS NOT NULL THEN
      RAISE NOTICE '%: already without it', r.fn;
      CONTINUE;
    END IF;
    v_at := array_position(string_to_array(r.after, ' '), v_code);
    IF v_at IS NULL OR length(v_src) - length(replace(v_src, r.becomes, '')) <> length(r.becomes) THEN
      RAISE EXCEPTION '% is not the body this was written for (%); nothing changed', r.fn, v_code;
    END IF;
    EXECUTE replace(pg_get_functiondef(v_oid), r.becomes, r.was);
    IF (SELECT prosrc FROM pg_proc WHERE oid = v_oid) <> replace(v_src, r.becomes, r.was) THEN
      RAISE EXCEPTION '%: more than the one part changed', r.fn;
    END IF;
    IF (SELECT concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) FROM pg_proc WHERE oid = v_oid) IS DISTINCT FROM v_meta THEN
      RAISE EXCEPTION '%: owner, grants, settings or signature changed', r.fn;
    END IF;
    RAISE NOTICE '%: as it was', r.fn;
  END LOOP;
END
$patch$;

DROP FUNCTION IF EXISTS public._hold_supplier_bills(uuid, text, text);

NOTIFY pgrst, 'reload schema';
