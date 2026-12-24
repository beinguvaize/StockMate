-- ==============================================================
-- Undo 20270253_return_own_gst_rate
-- ==============================================================
-- Puts back both bodies byte for byte (md5 checked) and drops the two new
-- functions. Writes no data: returns recorded meanwhile keep their figures.
-- Run only with the owner's yes.
SET LOCAL lock_timeout = '10s';
DO $undo$
DECLARE
  v_lines text := 'public.write_sales_return_lines(text,uuid,text,jsonb)';
  v_proc  text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
  v_def   text;
  v_a     text;
  v_b     text;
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
  EXECUTE replace(v_def, 'sales_return_refund_capped(', 'sales_return_refund_total(');

  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_lines::regprocedure) <> '3fa691a1cdc30df6b5c97d218bcf2c75'
     OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_proc::regprocedure) <> '5157b5104fc6cea97bfb39d003a45f19' THEN
    RAISE EXCEPTION 'undo did not give back the bodies before 20270253 exactly';
  END IF;
END $undo$;
DROP FUNCTION public.sales_return_refund_capped(text, uuid, text, numeric);
DROP FUNCTION public.sales_return_line_terms(text, uuid, text, jsonb);
NOTIFY pgrst, 'reload schema';
