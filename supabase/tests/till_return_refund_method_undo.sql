-- Undo of 20270291_till_return_refund_method.sql. Refuses once a till return named a
-- method or a shift, or was flagged: those facts are kept nowhere else.
DO $chk$
BEGIN
  IF EXISTS (SELECT 1 FROM public.till_returns)
     OR EXISTS (SELECT 1 FROM public.till_bill_exceptions WHERE kind = 'REFUND_NOT_ALLOWED') THEN
    RAISE EXCEPTION 'undo 20270291: there are till returns with a method or a shift; not undone';
  END IF;
END $chk$;
CREATE OR REPLACE FUNCTION public.till_process_return(p_return jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_uid     text := (auth.uid())::text;
  v_tenant  uuid := public.current_tenant_id();
  v_id      text;
  v_sale_id text;
  v_ret     record;
  v_sale    record;
  v_items   jsonb := '[]'::jsonb;
  e         jsonb;
  i         int;
  v_q       numeric;
  v_line    record;
  v_sold    numeric;
  v_back    numeric;
  v_value   numeric := 0;
  v_sub     numeric;
  v_total   numeric;
  v_date    date;
  v_client_total numeric;
  v_state   text;
  v_err     text;
  v_code    text;
  v_exc     uuid;
  v_out     jsonb;
  v_taken   boolean;
BEGIN
  IF v_uid IS NULL OR v_tenant IS NULL THEN
    RAISE EXCEPTION 'Access denied' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF jsonb_typeof(p_return) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'TILL_BILL_INVALID: the return must be a JSON object' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_id := p_return ->> 'return_id';
  IF v_id IS NULL OR v_id !~ '^[A-Za-z0-9][A-Za-z0-9_-]{7,63}$' THEN
    RAISE EXCEPTION 'TILL_BILL_INVALID: return_id must be 8 to 64 letters, digits, - or _' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  PERFORM pg_advisory_xact_lock(hashtextextended('till_return:' || v_id, 0));
  SELECT id, tenant_id, sale_id, total_amount, deleted_at INTO v_ret FROM public.sales_returns WHERE id = v_id;
  v_taken := FOUND;
  IF v_taken AND v_ret.tenant_id = v_tenant THEN
    RETURN jsonb_build_object('ok', true, 'duplicate', true, 'return_id', v_id, 'sale_id', v_ret.sale_id,
                              'total_amount', v_ret.total_amount, 'reversed', v_ret.deleted_at IS NOT NULL,
                              'server_time', now());
  END IF;

  BEGIN
    IF v_taken THEN
      RAISE EXCEPTION 'TILL_SALE_ID_TAKEN: this return id is already used; make a new id' USING ERRCODE = 'unique_violation';
    END IF;
    v_sale_id := p_return ->> 'sale_id';
    SELECT s.id, s.bill_no, s."shopId" AS client_id, s.discount, s.voided_at, s.deleted_at,
           COALESCE(s.gst_after_discount, false) AS gad, c.name AS client_name
      INTO v_sale
      FROM public.sales s LEFT JOIN public.clients c ON c.id = s."shopId" AND c.tenant_id = s.tenant_id
     WHERE s.id = v_sale_id AND s.tenant_id = v_tenant;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'TILL_SALE_UNKNOWN: the server has no bill % for this shop (send the bill first)', COALESCE(v_sale_id, '(none)')
        USING ERRCODE = 'no_data_found';
    END IF;
    IF v_sale.voided_at IS NOT NULL OR v_sale.deleted_at IS NOT NULL THEN
      RAISE EXCEPTION 'TILL_RETURN_ON_VOID: bill % is voided or deleted; nothing can be returned against it', COALESCE(v_sale.bill_no, v_sale_id)
        USING ERRCODE = 'check_violation';
    END IF;
    IF jsonb_typeof(p_return -> 'lines') IS DISTINCT FROM 'array' OR jsonb_array_length(p_return -> 'lines') = 0 THEN
      RAISE EXCEPTION 'TILL_BILL_INVALID: a return needs at least one line' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    FOR e, i IN SELECT x.it, x.ord FROM jsonb_array_elements(p_return -> 'lines') WITH ORDINALITY AS x(it, ord) LOOP
      v_q := public._till_num(e -> 'qty');
      IF v_q IS NULL OR v_q <= 0 THEN
        RAISE EXCEPTION 'TILL_BILL_INVALID: return line % has a bad quantity', i USING ERRCODE = 'invalid_parameter_value';
      END IF;
      SELECT si.product_id, si.product_name, si.rate, si.tax_rate, si.hsn_code INTO v_line
        FROM public.sale_items si
       WHERE si.sale_id = v_sale_id AND si.tenant_id = v_tenant AND si.deleted_at IS NULL
         AND si.product_id = e ->> 'product_id'
       ORDER BY si.line_no LIMIT 1;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'TILL_RETURN_NOT_ON_BILL: product % is not on bill %', e ->> 'product_id', COALESCE(v_sale.bill_no, v_sale_id)
          USING ERRCODE = 'check_violation';
      END IF;
      SELECT COALESCE(sum(si.quantity), 0) INTO v_sold FROM public.sale_items si
       WHERE si.sale_id = v_sale_id AND si.tenant_id = v_tenant AND si.deleted_at IS NULL AND si.product_id = v_line.product_id;
      SELECT COALESCE(sum(ri.quantity), 0) INTO v_back
        FROM public.sales_return_items ri JOIN public.sales_returns r ON r.id = ri.return_id
       WHERE r.sale_id = v_sale_id AND r.tenant_id = v_tenant AND r.deleted_at IS NULL AND ri.deleted_at IS NULL
         AND ri.product_id = v_line.product_id;
      v_back := v_back + COALESCE((SELECT sum((x ->> 'quantity')::numeric) FROM jsonb_array_elements(v_items) x
                                    WHERE x ->> 'id' = v_line.product_id), 0);
      IF v_back + v_q > v_sold THEN
        RAISE EXCEPTION 'TILL_RETURN_TOO_MANY: % sold %, already returned %, this return asks for %',
          v_line.product_name, v_sold, v_back, v_q USING ERRCODE = 'check_violation';
      END IF;
      v_items := v_items || jsonb_build_object('id', v_line.product_id, 'name', v_line.product_name,
        'quantity', v_q, 'rate', v_line.rate, 'taxRate', v_line.tax_rate, 'cess', 0, 'hsn', v_line.hsn_code);
      v_value := v_value + v_q * v_line.rate;
    END LOOP;

    -- The server's refund (see the header); process_sales_return replaces it
    -- with its own line figure for a GST-after-discount bill.
    SELECT COALESCE(sum(line_total), 0) INTO v_sub FROM public.sale_items
     WHERE sale_id = v_sale_id AND tenant_id = v_tenant AND deleted_at IS NULL;
    v_total := ROUND(v_value - CASE WHEN v_sub > 0 THEN COALESCE(v_sale.discount, 0) * v_value / v_sub ELSE 0 END, 2);

    IF COALESCE(p_return ->> 'returned_at', '') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}' THEN
      v_date := ((p_return ->> 'returned_at')::timestamptz AT TIME ZONE 'Asia/Kolkata')::date;
    ELSE
      v_date := (now() AT TIME ZONE 'Asia/Kolkata')::date;
    END IF;

    PERFORM public.process_sales_return(
      v_id, v_tenant, v_sale_id,
      (SELECT id FROM public.invoices WHERE id = 'INV-' || v_sale_id AND tenant_id = v_tenant),
      v_sale.client_id, v_sale.client_name, v_items, v_total,
      NULLIF(left(p_return ->> 'reason', 500), ''), v_date);

    SELECT total_amount INTO v_total FROM public.sales_returns WHERE id = v_id AND tenant_id = v_tenant;
    v_client_total := public._till_num(p_return -> 'client_total');
    IF v_client_total IS NOT NULL AND ROUND(v_client_total, 2) <> v_total THEN
      PERFORM public._till_flag(v_tenant, 'RETURN', v_id, v_sale_id, NULL, v_sale.bill_no, 'TOTAL_DIFFERS', 'TOTAL_DIFFERS',
        'The till''s refund is not the server''s; the server''s refund was booked',
        jsonb_build_object('client_total', v_client_total, 'server_total', v_total), NULL);
    END IF;
    UPDATE public.till_bill_exceptions
       SET status = 'RESOLVED', resolved_at = now(), resolved_by = v_uid, resolution_note = 'Accepted when sent again'
     WHERE tenant_id = v_tenant AND op = 'RETURN' AND ref_id = v_id AND kind = 'REFUSED' AND status = 'OPEN';
    v_out := jsonb_build_object('ok', true, 'duplicate', false, 'return_id', v_id, 'sale_id', v_sale_id,
                                'total_amount', v_total, 'server_time', now());
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_err = MESSAGE_TEXT;
    IF public._till_retryable(v_state) THEN RAISE; END IF;
    v_code := public._till_code(v_err, v_state, 'SERVER_REFUSED');
    v_exc := public._till_flag(v_tenant, 'RETURN', v_id, v_sale_id, NULL, NULL, 'REFUSED', v_code, v_err,
      jsonb_build_object('sqlstate', v_state), p_return);
    RETURN jsonb_build_object('ok', false, 'refused', true, 'return_id', v_id, 'code', v_code,
                              'message', v_err, 'exception_id', v_exc, 'server_time', now());
  END;
  RETURN v_out;
END
$function$;
CREATE OR REPLACE FUNCTION public._till_shift_expected(p_tenant uuid, p_shift uuid, p_opening numeric)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  WITH pay AS (
    SELECT upper(p.x ->> 'method') AS m, sum((p.x ->> 'amount')::numeric) AS a
      FROM public.till_sales ts
      JOIN public.sales s ON s.id = ts.sale_id AND s.tenant_id = ts.tenant_id
     CROSS JOIN LATERAL jsonb_array_elements(ts.payments) AS p(x)
     WHERE ts.tenant_id = p_tenant AND ts.shift_id = p_shift
       AND s.voided_at IS NULL AND s.deleted_at IS NULL
       AND upper(p.x ->> 'method') <> 'CREDIT'
     GROUP BY 1
  )
  SELECT jsonb_build_object('CASH', p_opening + COALESCE((SELECT a FROM pay WHERE m = 'CASH'), 0))
         || COALESCE((SELECT jsonb_object_agg(m, a) FROM pay WHERE m <> 'CASH'), '{}'::jsonb)
$function$;
DROP FUNCTION public._till_refund_without_right();
ALTER TABLE public.till_bill_exceptions DROP CONSTRAINT till_bill_exceptions_kind_check;
ALTER TABLE public.till_bill_exceptions ADD CONSTRAINT till_bill_exceptions_kind_check CHECK (kind IN (
  'REFUSED', 'STOCK_BELOW_ZERO', 'CREDIT_LIMIT_PASSED', 'TOTAL_DIFFERS', 'TENDER_BOOKED_DIFFERENTLY',
  'SALE_TIME_NOT_KEPT', 'DUPLICATE_DIFFERS', 'SHIFT_DIFFERENCE'));
DO $p$
DECLARE v_src text := (SELECT prosrc FROM pg_proc WHERE oid = 'public.shop_backup_excluded()'::regprocedure);
BEGIN
  IF position(', ''till_returns''' IN v_src) = 0 THEN RAISE EXCEPTION 'undo 20270291: till_returns is not in shop_backup_excluded'; END IF;
  EXECUTE format($f$CREATE OR REPLACE FUNCTION public.shop_backup_excluded()
RETURNS text[] LANGUAGE sql IMMUTABLE AS %L$f$, replace(v_src, ', ''till_returns''', ''));
END $p$;
DROP TABLE public.till_returns;
NOTIFY pgrst, 'reload schema';
