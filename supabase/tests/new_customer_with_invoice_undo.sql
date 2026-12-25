-- Undo of 20270284_new_customer_with_invoice.sql: the body as it was, exactly. Before the undo of 20270282.
-- Customers added meanwhile stay. Run twice, the second run changes nothing.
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
  FOR r IN SELECT * FROM (VALUES
    ('convert_sale_to_invoice', '5f6115b4637598b4d61f3a24264ccc75 090174a441a52f047715afcdc9966a23 10b6dae02b7b5b31bfd68dc06abeaeff',
$was$  -- new_customer_with_invoice (20270284): a customer the shop does not have yet is added here, with the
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
$was$,
$new$  v_fy       := public.current_indian_fy();
$new$)) x(fn, bodies, was, new)
  LOOP
    SELECT count(*), min(oid::bigint)::oid INTO v_n, v_oid FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.fn;
    IF v_n <> 1 THEN
      RAISE EXCEPTION '% has % versions here, not one; nothing changed', r.fn, v_n;
    END IF;
    SELECT prosrc, concat_ws('|', proowner, proacl, provolatile, prosecdef, proconfig, pg_get_function_arguments(oid)) INTO v_src, v_meta FROM pg_proc WHERE oid = v_oid;
    IF position(v_mark IN v_src) = 0 THEN
      RAISE NOTICE '%: already without it', r.fn;
      CONTINUE;
    END IF;
    v_code := md5(regexp_replace(regexp_replace(replace(replace(v_src, r.was, r.new), v_282, ''), E'\n *IF COALESCE\\(current_setting\\(''app\\.plan_lock_open''[^\n]*', '', 'g'), '--[^\n]*', '', 'g'));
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
    RAISE NOTICE '%: as it was', r.fn;
  END LOOP;
END
$patch$;

NOTIFY pgrst, 'reload schema';
