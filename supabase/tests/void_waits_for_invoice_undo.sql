-- Undo of 20270283_void_waits_for_invoice.sql: the body as it was, exactly. Before the undo of 20270282 and 20270274.
-- Run twice, the second run changes nothing.
SET LOCAL lock_timeout = '10s';

DO $patch$
DECLARE
  v_mark text := 'void_waits_for_invoice (20270283)';
  r      record;
  v_oid  oid;
  v_n    int;
  v_src  text;
  v_code text;
  v_meta text;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    ('void_sale', '3bb1791e7cd0120fd2e208db548541c1 0ac92deb20f1a472ee283d070ee89d7e e8827d2380318b3a57ba18aae18f429f',
$was$  SELECT * INTO v_sale FROM public.sales WHERE id = v_sale.id FOR NO KEY UPDATE;
  IF v_sale.voided_at IS NOT NULL THEN RETURN; END IF;
  -- void_waits_for_invoice (20270283): asked with the bill held, so an invoice that was being made for it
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
$was$,
$new$  SELECT * INTO v_sale FROM public.sales WHERE id = v_sale.id FOR NO KEY UPDATE;
  IF v_sale.voided_at IS NOT NULL THEN RETURN; END IF;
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
    v_code := md5(regexp_replace(regexp_replace(replace(v_src, r.was, r.new), E'\n *IF COALESCE\\(current_setting\\(''app\\.plan_lock_open''[^\n]*', '', 'g'), '--[^\n]*', '', 'g'));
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
