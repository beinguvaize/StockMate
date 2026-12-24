-- ============================================================================
-- A returned line gives back its own GST rate, and never more than the bill
-- ============================================================================
--
-- NOT APPLIED. Waits for the Tester and the owner's word.
--
-- The faults (bills with gst_after_discount only, 20270171):
--   1. The GST rate and discount share of a return line are read per PRODUCT:
--      the rate of the product's FIRST line on the bill. A bill can hold one
--      product on two lines at two rates (the rate is changed while the bill
--      is open, then the item is added again with another option). Rs 100 @5%
--      + Rs 100 @18% bills Rs 223; returning all of it gave back Rs 210, or
--      Rs 236 with the 18% line first. In a shop whose prices hold GST the
--      refund was right, but the GST taken back in the books was not.
--   2. Nothing compared the refund with the bill, so Rs 236 went out on Rs 223.
--
-- The rules:
--   1. A return line takes the terms (rate, discount share per unit) of the
--      bill's lines of that product AT THE RATE THE LINE SAYS ("taxRate", sent
--      by the web and the phone since 20270171, and by the till), while that
--      rate still has enough units not returned. Otherwise the first rate, in
--      bill order, that has enough. If none has (one return line covering
--      units sold at two rates), exactly the old terms: the first line's rate
--      and the product's whole share. A product sold at one rate keeps
--      exactly the figures it had.
--   2. A bill gives back at most its total, over all its standing returns:
--        - over by Rs 1 or less: rounding (the bill rounds once, a return
--          twice; a document's total is to the rupee). The refund is cut to
--          what is left of the bill.
--        - a marked bill, over by more: refused, nothing is written.
--            HINT REFUND_ABOVE_BILL, ERRCODE 23514
--        - an unmarked bill, over by more: cut to what is left, NOT refused.
--          Its refund is the client's units x price, which never took off the
--          bill's discount (all old bills, and shops with no GST today), so a
--          refusal would block ordinary returns of discounted bills.
--      "The bill" is its total, not the money received: a return of a credit
--      bill lowers what the customer owes.
--
-- Unchanged: a return with no bill; stock, batches and cost; the profit rule;
-- rows already stored. No table, column or trigger. Signatures kept.
--
-- Patched by anchor (each found exactly once) with an md5 guard on both
-- bodies as read on DEV on 24 Dec 2026. Undo:
-- supabase/tests/return_own_gst_rate_undo.sql
-- ============================================================================

SET LOCAL lock_timeout = '10s';

CREATE OR REPLACE FUNCTION public.sales_return_line_terms(
  p_return_id text, p_tenant_id uuid, p_sale_id text, p_items jsonb)
RETURNS TABLE (ord bigint, product_id text, tax_rate numeric, qty numeric, share numeric)
LANGUAGE plpgsql STABLE
SET search_path TO 'public'
AS $function$
-- return_own_gst_rate (20270253)
DECLARE
  v_used jsonb := '{}'::jsonb;  -- units this return already placed: "product|rate" -> units
  l      record;
  g      record;
  v_key  text;
BEGIN
  FOR l IN
    SELECT e.ord AS n, e.it->>'id' AS pid,
           CASE WHEN (e.it->>'quantity') ~ '^[0-9]+(\.[0-9]+)?$' THEN (e.it->>'quantity')::numeric END AS q,
           CASE WHEN (e.it->>'taxRate')  ~ '^[0-9]+(\.[0-9]+)?$' THEN (e.it->>'taxRate')::numeric END AS said
      FROM jsonb_array_elements(p_items) WITH ORDINALITY AS e(it, ord)
     ORDER BY e.ord
  LOOP
    CONTINUE WHEN l.pid IS NULL OR COALESCE(l.q, 0) <= 0;

    SELECT s.rate, s.sold, s.share, s.rates, s.all_sold, s.all_share, s.first_rate,
           s.sold - COALESCE(b.back, 0) - COALESCE((v_used->>(l.pid || '|' || s.rate))::numeric, 0) >= l.q - 0.0005 AS fits
      INTO g
      FROM (
        SELECT x.*, count(*) OVER () AS rates, sum(x.sold) OVER () AS all_sold, sum(x.share) OVER () AS all_share,
               first_value(x.rate) OVER (ORDER BY x.first_line) AS first_rate
          FROM (
            SELECT trim_scale(COALESCE(si.tax_rate, 0)) AS rate, min(si.line_no) AS first_line,
                   sum(COALESCE(si.quantity, 0)) AS sold, sum(COALESCE(sh.share, 0)) AS share
              FROM public.sale_items si
              LEFT JOIN public.sale_order_discount_shares(p_sale_id) sh ON sh.line_no = si.line_no
             WHERE si.sale_id = p_sale_id AND si.tenant_id = p_tenant_id
               AND si.deleted_at IS NULL AND si.product_id = l.pid
             GROUP BY 1) x
      ) s
      LEFT JOIN (
        SELECT trim_scale(COALESCE(ri.tax_rate, 0)) AS rate, sum(ri.quantity) AS back
          FROM public.sales_return_items ri
          JOIN public.sales_returns r ON r.id = ri.return_id AND r.tenant_id = ri.tenant_id
         WHERE r.sale_id = p_sale_id AND r.tenant_id = p_tenant_id AND r.deleted_at IS NULL
           AND r.id <> p_return_id AND ri.deleted_at IS NULL AND ri.product_id = l.pid
         GROUP BY 1
      ) b ON b.rate = s.rate
     ORDER BY 8 DESC, (s.rate = l.said) DESC NULLS LAST, s.first_line
     LIMIT 1;
    CONTINUE WHEN NOT FOUND;

    ord := l.n; product_id := l.pid;
    IF g.rates = 1 OR NOT g.fits THEN
      tax_rate := g.first_rate; qty := g.all_sold; share := g.all_share;
    ELSE
      tax_rate := g.rate; qty := g.sold; share := g.share;
      v_key := l.pid || '|' || g.rate;
      v_used := v_used || jsonb_build_object(v_key, COALESCE((v_used->>v_key)::numeric, 0) + l.q);
    END IF;
    RETURN NEXT;
  END LOOP;
END;
$function$;

CREATE OR REPLACE FUNCTION public.sales_return_refund_capped(
  p_return_id text, p_tenant_id uuid, p_sale_id text, p_client_total numeric)
RETURNS numeric
LANGUAGE plpgsql STABLE
SET search_path TO 'public'
AS $function$
-- return_own_gst_rate (20270253): sales_return_refund_total, held to the bill.
DECLARE
  v_refund numeric := public.sales_return_refund_total(p_return_id, p_tenant_id, p_sale_id, p_client_total);
  v_bill   numeric;
  v_marked boolean;
  v_left   numeric;
BEGIN
  IF p_sale_id IS NULL OR v_refund IS NULL THEN RETURN v_refund; END IF;
  SELECT ROUND(COALESCE(s."totalAmount", 0), 2), COALESCE(s.gst_after_discount, false)
    INTO v_bill, v_marked
    FROM public.sales s WHERE s.id = p_sale_id AND s.tenant_id = p_tenant_id;
  IF NOT FOUND THEN RETURN v_refund; END IF;
  SELECT GREATEST(v_bill - COALESCE(sum(r.total_amount), 0), 0) INTO v_left
    FROM public.sales_returns r
   WHERE r.sale_id = p_sale_id AND r.tenant_id = p_tenant_id
     AND r.deleted_at IS NULL AND r.id <> p_return_id;

  IF v_refund <= v_left THEN RETURN v_refund; END IF;
  IF v_marked AND v_refund - v_left > 1 THEN
    RAISE EXCEPTION USING
      MESSAGE = format('This return comes to Rs %s, but only Rs %s of this bill is left to give back.',
                       to_char(v_refund, 'FM999999999990.00'), to_char(v_left, 'FM999999999990.00')),
      DETAIL  = format('Bill Rs %s, already given back Rs %s.',
                       to_char(v_bill, 'FM999999999990.00'), to_char(v_bill - v_left, 'FM999999999990.00')),
      HINT    = 'REFUND_ABOVE_BILL', ERRCODE = '23514';
  END IF;
  RETURN v_left;
END;
$function$;

-- Internal: called by the return writers only (SECURITY DEFINER, as their owner).
REVOKE ALL ON FUNCTION public.sales_return_line_terms(text, uuid, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sales_return_refund_capped(text, uuid, text, numeric) FROM PUBLIC, anon, authenticated;

DO $patch$
DECLARE
  v_lines text := 'public.write_sales_return_lines(text,uuid,text,jsonb)';
  v_proc  text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
  v_def   text;
  v_a     text;
  v_b     text;
  v_was   record;
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_lines::regprocedure) <> '3fa691a1cdc30df6b5c97d218bcf2c75' THEN
    RAISE EXCEPTION 'write_sales_return_lines is not the body 20270253 was written for';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_proc::regprocedure) <> '5157b5104fc6cea97bfb39d003a45f19' THEN
    RAISE EXCEPTION 'process_sales_return is not the body 20270253 was written for';
  END IF;

  -- 1. the line's own terms instead of the product's
  v_def := pg_get_functiondef(v_lines::regprocedure);
  v_a := $a$  LEFT JOIN (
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
  v_b := $b$  -- return_own_gst_rate (20270253): the terms of the bill's lines at this
  -- line's own GST rate, not the product's first line.
  LEFT JOIN public.sales_return_line_terms(p_return_id, p_tenant_id, p_sale_id,
              CASE WHEN v_on THEN p_items ELSE '[]'::jsonb END) sl
    ON sl.ord = s.ord
$b$;
  IF (length(v_def) - length(replace(v_def, v_a, ''))) / length(v_a) <> 1 THEN
    RAISE EXCEPTION 'write_sales_return_lines anchor not found exactly once';
  END IF;
  EXECUTE replace(v_def, v_a, v_b);

  -- 2. the refund held to the bill
  SELECT proacl, proowner, provolatile, prosecdef, proconfig INTO v_was FROM pg_proc WHERE oid = v_proc::regprocedure;
  v_def := pg_get_functiondef(v_proc::regprocedure);
  v_a := 'p_items, public.sales_return_refund_total(p_id, p_tenant_id, p_sale_id, p_total_amount), p_reason, p_date';
  v_b := 'p_items, public.sales_return_refund_capped(p_id, p_tenant_id, p_sale_id, p_total_amount), p_reason, p_date';
  IF (length(v_def) - length(replace(v_def, v_a, ''))) / length(v_a) <> 1 THEN
    RAISE EXCEPTION 'process_sales_return anchor not found exactly once';
  END IF;
  EXECUTE replace(v_def, v_a, v_b);
  IF (SELECT ROW(proacl, proowner, provolatile, prosecdef, proconfig) FROM pg_proc WHERE oid = v_proc::regprocedure)
     IS DISTINCT FROM ROW(v_was.proacl, v_was.proowner, v_was.provolatile, v_was.prosecdef, v_was.proconfig) THEN
    RAISE EXCEPTION 'process_sales_return: grants, owner or settings changed';
  END IF;
END $patch$;

NOTIFY pgrst, 'reload schema';
