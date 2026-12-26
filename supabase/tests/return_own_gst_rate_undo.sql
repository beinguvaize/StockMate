-- ==============================================================
-- Undo 20270253_return_own_gst_rate
-- ==============================================================
-- Puts back the three bodies byte for byte (md5 checked) and drops the four
-- new functions. Writes no data: returns recorded meanwhile keep their figures.
-- Run only with the owner's yes.
SET LOCAL lock_timeout = '10s';
DO $undo$
DECLARE
  v_lines text := 'public.write_sales_return_lines(text,uuid,text,jsonb)';
  v_proc  text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
  v_def   text;
  v_a     text;
  v_b     text;
  v_pair  text[];
BEGIN
  v_def := pg_get_functiondef(v_lines::regprocedure);
  v_b := $a$  LEFT JOIN (
    SELECT si.product_id,
           sum(COALESCE(si.quantity, 0)) AS qty,
           sum(COALESCE(sh.share, 0)) AS share,
           (array_agg(si.tax_rate ORDER BY si.line_no))[1] AS tax_rate
      FROM public.sale_items si
      LEFT JOIN public.sale_order_discount_shares(p_sale_id) sh ON sh.line_no = si.line_no
     WHERE v_on AND si.sale_id = p_sale_id AND si.tenant_id = p_tenant_id
       AND si.deleted_at IS NULL AND si.product_id IS NOT NULL
     GROUP BY si.product_id
  ) sl ON sl.product_id = (s.it->>'id')
$a$;
  v_a := $b$  -- return_own_gst_rate (20270253): the terms of the bill's lines at this
  -- line's own GST rate, not the product's first line.
  LEFT JOIN public.sales_return_line_terms(p_return_id, p_tenant_id, p_sale_id,
              CASE WHEN v_on THEN p_items ELSE '[]'::jsonb END) sl
    ON sl.ord = s.ord
$b$;
  IF position(v_a IN v_def) = 0 THEN RAISE EXCEPTION 'write_sales_return_lines is not the 20270253 body; nothing undone'; END IF;
  EXECUTE replace(v_def, v_a, v_b);

  v_def := pg_get_functiondef(v_proc::regprocedure);
  IF position('sales_return_refund_capped(' IN v_def) = 0 THEN
    RAISE EXCEPTION 'process_sales_return is not the 20270253 body; nothing undone';
  END IF;
  EXECUTE replace(v_def, 'sales_return_refund_capped(p_id, p_tenant_id, p_sale_id, p_client_id, p_total_amount)',
                         'sales_return_refund_total(p_id, p_tenant_id, p_sale_id, p_total_amount)');

  v_def := pg_get_functiondef('public.till_process_return(jsonb)'::regprocedure);
  v_a := $a$      v_items := v_items || jsonb_build_object('id', v_line.product_id, 'name', v_line.product_name,
        'quantity', v_q, 'rate', v_line.rate, 'taxRate', v_line.tax_rate, 'cess', 0, 'hsn', v_line.hsn_code);
      v_value := v_value + v_q * v_line.rate;
$a$;
  v_b := $b$      -- return_own_gst_rate (20270253): the bill's line the till names, else its lines in order, by what each has left.
      SELECT v_items || jsonb_agg(jsonb_build_object('id', v_line.product_id, 'name', t.product_name,
               'quantity', t.qty, 'rate', t.rate, 'taxRate', t.tax_rate, 'cess', 0, 'hsn', t.hsn_code)),
             v_value + sum(t.qty * t.rate)
        INTO v_items, v_value
        FROM public.till_return_split(v_tenant, v_sale_id, v_line.product_id, v_q, v_items,
               CASE WHEN e ->> 'line_no' ~ '^[0-9]{1,6}$' THEN (e ->> 'line_no')::int END) t;
$b$;
  IF position(v_b IN v_def) = 0 THEN RAISE EXCEPTION 'till_process_return is not the 20270253 body; nothing undone'; END IF;
  v_def := replace(v_def, v_b, v_a);
  -- the pairs of the migration, back: [before, after]
  FOREACH v_pair SLICE 1 IN ARRAY ARRAY[
    [$a$  v_value   numeric := 0;
$a$, $b$  v_value   numeric := 0;
  v_goods   numeric;  -- 20270253: what the goods are worth, before the bill's limit
  v_over    numeric;  -- 20270253: what the till paid above what was booked
  v_how     text;     -- 20270253: how the till gave it: CASH, UPI, CARD or CREDIT
  v_paid    boolean;  -- 20270253: the money paid on a walk-in bill was the limit, not the bill
$b$],
    [$a$    PERFORM public.process_sales_return(
$a$, $b$    v_goods := v_total;
    -- 20270253: this return is cut to what the bill has left, not refused (sales_return_refund_capped)
    PERFORM set_config('app.till_return', v_id, true);
    PERFORM public.process_sales_return(
$b$],
    [$a$    IF v_client_total IS NOT NULL AND ROUND(v_client_total, 2) <> v_total THEN
      PERFORM public._till_flag(v_tenant, 'RETURN', v_id, v_sale_id, NULL, v_sale.bill_no, 'TOTAL_DIFFERS', 'TOTAL_DIFFERS',
        'The till''s refund is not the server''s; the server''s refund was booked',
        jsonb_build_object('client_total', v_client_total, 'server_total', v_total), NULL);
    END IF;
$a$, $b$    PERFORM set_config('app.till_return', '', true);
    v_goods := public.sales_return_refund_total(v_id, v_tenant, v_sale_id, v_goods);
    v_over := ROUND(v_client_total, 2) - v_total;
    v_how := COALESCE(NULLIF(upper(btrim(left(p_return ->> 'refund_method', 20))), ''),
                      CASE WHEN NULLIF(btrim(COALESCE(v_sale.client_id, '')), '') IS NULL THEN 'CASH' ELSE 'CREDIT' END);
    -- cut although the bill has more to give back: only the money paid can have been the limit
    v_paid := v_goods > v_total AND NULLIF(btrim(COALESCE(v_sale.client_id, '')), '') IS NULL
          AND (SELECT ROUND(s."totalAmount", 2) FROM public.sales s WHERE s.id = v_sale_id AND s.tenant_id = v_tenant)
            > (SELECT sum(r.total_amount) FROM public.sales_returns r WHERE r.sale_id = v_sale_id AND r.tenant_id = v_tenant AND r.deleted_at IS NULL);
    IF v_over <> 0 OR v_goods - v_total > 1 THEN
      PERFORM public._till_flag(v_tenant, 'RETURN', v_id, v_sale_id, NULL, v_sale.bill_no, 'TOTAL_DIFFERS',
        CASE WHEN v_goods - v_total > 1 THEN 'REFUND_CUT' ELSE 'TOTAL_DIFFERS' END,
        CASE WHEN v_goods <= v_total AND NOT (v_over > 0 AND (SELECT sum(r.total_amount) FROM public.sales_returns r  -- all of the bill is back
                    WHERE r.sale_id = v_sale_id AND r.tenant_id = v_tenant AND r.deleted_at IS NULL)
                 >= (SELECT ROUND(s."totalAmount", 2) FROM public.sales s WHERE s.id = v_sale_id AND s.tenant_id = v_tenant)) THEN 'The till''s refund is not the server''s; the server''s refund was booked'
             WHEN v_over > 0 AND v_how = 'CREDIT' AND NULLIF(btrim(COALESCE(v_sale.client_id, '')), '') IS NOT NULL
               THEN format('Till gave the customer Rs %s more credit than the bill had left. Rs %s was booked on the account; tell the customer.', v_over, v_total)
             WHEN v_paid AND v_over > 0
               THEN format('Till paid Rs %s more than was left of the money paid on this bill: enter it by hand. Rs %s was booked.', v_over, v_total)
             WHEN v_over > 0
               THEN format('Till paid Rs %s more than the bill had left: enter it by hand. Rs %s was booked.', v_over, v_total)
             ELSE format(CASE WHEN v_paid THEN 'Goods worth Rs %s came back, but only Rs %s was left of the money paid on this bill. Rs %s was booked.'
                              ELSE 'Goods worth Rs %s came back, but the bill had only Rs %s left to give back. Rs %s was booked.' END, v_goods, v_total, v_total)
               || CASE WHEN v_over < 0 THEN format(' The till paid Rs %s.', ROUND(v_client_total, 2)) ELSE '' END END,
        jsonb_build_object('client_total', v_client_total, 'server_total', v_total, 'refund_method', v_how)
          || CASE WHEN v_goods > v_total THEN jsonb_build_object('goods_value', v_goods) ELSE '{}' END
          || CASE WHEN v_paid THEN jsonb_build_object('limited_by', 'PAID') ELSE '{}' END, NULL);
    END IF;
$b$]] LOOP
    IF (length(v_def) - length(replace(v_def, v_pair[2], ''))) / length(v_pair[2]) <> 1 THEN
      RAISE EXCEPTION 'till_process_return is not the 20270253 body; nothing undone';
    END IF;
    v_def := replace(v_def, v_pair[2], v_pair[1]);
  END LOOP;
  EXECUTE v_def;

  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_lines::regprocedure) <> '3fa691a1cdc30df6b5c97d218bcf2c75'
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.till_process_return(jsonb)'::regprocedure) <> 'e0fe3d4e4e89b6171981b7536204f63d'
     -- the body before: with or without 20270237 and 20270240
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_proc::regprocedure) NOT IN (
          '973226504d91c48160ced9aa29885a2f', 'd7da9d036744dbec88bf2bb9c4b379b1',
          '98448836bfd57b2d4ea4e6fadd861c97', '24d2bca49757be78a3f67a3ffbac1bc7') THEN
    RAISE EXCEPTION 'undo did not give back the bodies before 20270253 exactly';
  END IF;
END $undo$;
DROP FUNCTION public.sales_return_refund_capped(text, uuid, text, text, numeric);
DROP FUNCTION public.till_return_split(uuid, text, text, numeric, jsonb, integer);
DROP FUNCTION public.sales_return_line_terms(text, uuid, text, jsonb);
DROP FUNCTION public.sale_units_back(uuid, text, text, text, jsonb);
NOTIFY pgrst, 'reload schema';
