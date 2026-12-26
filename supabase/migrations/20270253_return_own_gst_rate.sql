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
--      bill's lines of that product at the PRICE and the RATE the line says
--      ("rate", "taxRate", sent by the web and the phone since 20270171, and by
--      the till), while those lines still have enough units not returned. The
--      price goes first: 5 at Rs 100 and 5 free carry the whole discount on the
--      five that were paid. Otherwise the first lines, in bill order, that have
--      enough. If none has (one return line covering units sold at two rates or
--      prices), exactly the old terms: the first line's rate and the product's
--      whole share. A product sold at one rate and one price keeps exactly the
--      figures it had.
--   2. A bill gives back at most its total, over all its standing returns:
--        - over by Rs 1 or less: rounding (the bill rounds once, a return
--          twice; a document's total is to the rupee). The refund is cut to
--          what is left of the bill.
--        - a marked bill, over by more: refused, nothing is written.
--            HINT REFUND_ABOVE_BILL, ERRCODE 23514
--          Not when a returned product is on more than one line of the bill:
--          its discount is shared per unit over those lines, and an old app
--          can send them as one line, so an honest return can come out above.
--          That one is cut.
--          Nor for a till's return (till_process_return): the till has paid before the
--          server answers, and a refusal would leave stock and books without the return.
--          It is cut, and put on the owner's list when more than Rs 1 is cut (REFUND_CUT)
--          or the till paid another figure. What a till paid above what was left is booked
--          nowhere: the list says to enter it by hand.
--          When the money paid on a walk-in bill was the limit (3.) and not the bill, the
--          list says that instead (detail limited_by PAID).
--          How it is known: till_process_return says its return id in app.till_return for the
--          one call, and only a return with that id is cut. Not by the bill: a web return of a
--          till's bill is refused as any other.
--        - an unmarked bill, over by more: cut to what is left, NOT refused.
--          Its refund is the client's units x price, which never took off the
--          bill's discount (all old bills, and shops with no GST today), so a
--          refusal would block ordinary returns of discounted bills.
--      "The bill" is its total, not the money received: a return of a
--      customer's credit bill lowers what they owe.
--
--   3. A return with no customer pays its value out in cash at once. On a bill
--      not fully paid it paid out the whole value (Rs 90 back on Rs 50 paid).
--      It is now cut to what was paid and not yet paid back. A bill marked PAID
--      counts as paid in full. For a customer nothing changes: money back was
--      already held to the credit they hold.
--   4. A till return names a product and a quantity, nothing else. It took the
--      price and rate of the product's FIRST bill line for every unit. It now
--      takes the bill's lines in order, by what each has left
--      (till_return_split), so returning both lines of a two-rate product
--      gives back both. A product on one line: exactly as before.
--      The till pays before the server answers, so it can say which line it paid
--      for: "line_no", the line's place on the bill it sent, from 1. It counts
--      when it is a line of that product whose price and rate have the units
--      left; otherwise, and without it, the order above. sale_items.line_no is
--      that place (write_sale_lines); an edit of the bill numbers again.
--
-- Unchanged: a return with no bill; stock, batches and cost; the profit rule;
-- rows already stored. No table, column or trigger. Signatures kept.
--
-- Goes in after 20270262, 20270265, 20270272 and 20270274 (stock rows in one
-- order, the same document waits); refused before them.
-- Patched by anchor (each found exactly once) with an md5 guard. It can go in
-- before or after 20270237 and 20270240, which patch other places of
-- process_sales_return by anchor too: the four bodies those two can leave are
-- all accepted, and the undo gives back the same one.
-- Undo: supabase/tests/return_own_gst_rate_undo.sql
-- ============================================================================

SET LOCAL lock_timeout = '10s';

-- What the bill's standing returns gave back of one product, per price and rate
-- of the bill. A returned line goes to the bill's price nearest to its own,
-- within half a paisa (a form may round the price: 10.005 goes back as 10.01).
-- A price takes no more than the bill sold at it: what does not fit goes to the
-- next price within half a paisa. Units that fit none (an older return at another
-- price or rate) come as one row with price NULL.
--   p_except: the return being written; p_taken: its items so far (the till).
CREATE OR REPLACE FUNCTION public.sale_units_back(
  p_tenant_id uuid, p_sale_id text, p_product_id text, p_except text, p_taken jsonb)
RETURNS TABLE (price numeric, tax numeric, units numeric)
LANGUAGE plpgsql STABLE
SET search_path TO 'public'
AS $function$
-- return_own_gst_rate (20270253)
DECLARE
  bp numeric[]; bt numeric[]; bq numeric[];              -- given back: price, rate, units still to place
  gp numeric[]; gt numeric[]; gs numeric[]; gl numeric[];  -- the bill: price, rate, sold, room left
  r  record;
  m  numeric;
BEGIN
  SELECT array_agg(b.p ORDER BY b.p, b.t), array_agg(b.t ORDER BY b.p, b.t), array_agg(b.q ORDER BY b.p, b.t) INTO bp, bt, bq
    FROM (SELECT x.p, x.t, sum(x.q) AS q
            FROM (SELECT COALESCE(ri.rate, 0) AS p, COALESCE(ri.tax_rate, 0) AS t, COALESCE(ri.quantity, 0) AS q
                    FROM public.sales_return_items ri JOIN public.sales_returns sr ON sr.id = ri.return_id AND sr.tenant_id = ri.tenant_id
                   WHERE sr.sale_id = p_sale_id AND sr.tenant_id = p_tenant_id AND sr.deleted_at IS NULL AND ri.deleted_at IS NULL
                     AND ri.product_id = p_product_id AND sr.id IS DISTINCT FROM p_except
                  UNION ALL
                  SELECT COALESCE((i->>'rate')::numeric, 0), COALESCE((i->>'taxRate')::numeric, 0), (i->>'quantity')::numeric
                    FROM jsonb_array_elements(p_taken) i WHERE i->>'id' = p_product_id) x
           GROUP BY 1, 2) b;
  IF bp IS NULL THEN RETURN; END IF;
  SELECT array_agg(g.p ORDER BY g.ln, g.p), array_agg(g.t ORDER BY g.ln, g.p), array_agg(g.q ORDER BY g.ln, g.p) INTO gp, gt, gs
    FROM (SELECT COALESCE(si.rate, 0) AS p, COALESCE(si.tax_rate, 0) AS t, min(si.line_no) AS ln, sum(COALESCE(si.quantity, 0)) AS q
            FROM public.sale_items si
           WHERE si.sale_id = p_sale_id AND si.tenant_id = p_tenant_id AND si.deleted_at IS NULL AND si.product_id = p_product_id
           GROUP BY 1, 2) g;
  gl := gs;
  FOR r IN
    SELECT g.i, b.j FROM unnest(gp, gt) WITH ORDINALITY g(p, t, i)
      JOIN unnest(bp, bt) WITH ORDINALITY b(p, t, j) ON b.t = g.t AND abs(g.p - b.p) <= 0.00501
     ORDER BY abs(g.p - b.p), g.i, b.j
  LOOP
    m := LEAST(gl[r.i], bq[r.j]);
    CONTINUE WHEN m <= 0;
    gl[r.i] := gl[r.i] - m; bq[r.j] := bq[r.j] - m;
  END LOOP;
  RETURN QUERY SELECT g.p, g.t, g.s - g.l FROM unnest(gp, gt, gs, gl) g(p, t, s, l) WHERE g.s <> g.l
     UNION ALL SELECT NULL, NULL, sum(b.q) FROM unnest(bq) b(q) HAVING sum(b.q) > 0;
END;
$function$;

CREATE OR REPLACE FUNCTION public.sales_return_line_terms(
  p_return_id text, p_tenant_id uuid, p_sale_id text, p_items jsonb)
RETURNS TABLE (ord bigint, product_id text, tax_rate numeric, qty numeric, share numeric)
LANGUAGE plpgsql STABLE
SET search_path TO 'public'
AS $function$
-- return_own_gst_rate (20270253)
DECLARE
  v_used jsonb := '{}'::jsonb;  -- units this return already placed: "product|rate|price" -> units
  l      record;
  g      record;
  v_key  text;
BEGIN
  FOR l IN
    SELECT e.ord AS n, e.it->>'id' AS pid,
           CASE WHEN (e.it->>'quantity') ~ '^[0-9]+(\.[0-9]+)?$' THEN (e.it->>'quantity')::numeric END AS q,
           CASE WHEN (e.it->>'taxRate')  ~ '^[0-9]+(\.[0-9]+)?$' THEN (e.it->>'taxRate')::numeric END AS said,
           CASE WHEN (e.it->>'rate')     ~ '^[0-9]+(\.[0-9]+)?$' THEN (e.it->>'rate')::numeric END AS price
      FROM jsonb_array_elements(p_items) WITH ORDINALITY AS e(it, ord)
     ORDER BY e.ord
  LOOP
    CONTINUE WHEN l.pid IS NULL OR COALESCE(l.q, 0) <= 0;

    SELECT s.rate, s.price, s.sold, s.share, s.rates, s.all_sold, s.all_share, s.first_rate,
           s.sold - COALESCE(b.units, 0) - COALESCE((v_used->>(l.pid || '|' || s.rate || '|' || s.price))::numeric, 0) >= l.q - 0.0005 AS fits
      INTO g
      FROM (
        SELECT x.*, count(*) OVER () AS rates, sum(x.sold) OVER () AS all_sold, sum(x.share) OVER () AS all_share,
               first_value(x.rate) OVER (ORDER BY x.first_line) AS first_rate
          FROM (
            SELECT trim_scale(COALESCE(si.tax_rate, 0)) AS rate, trim_scale(COALESCE(si.rate, 0)) AS price, min(si.line_no) AS first_line,
                   sum(COALESCE(si.quantity, 0)) AS sold, sum(COALESCE(sh.share, 0)) AS share
              FROM public.sale_items si
              LEFT JOIN public.sale_order_discount_shares(p_sale_id) sh ON sh.line_no = si.line_no
             WHERE si.sale_id = p_sale_id AND si.tenant_id = p_tenant_id
               AND si.deleted_at IS NULL AND si.product_id = l.pid
             GROUP BY 1, 2) x
      ) s
      LEFT JOIN public.sale_units_back(p_tenant_id, p_sale_id, l.pid, p_return_id, '[]'::jsonb) b ON b.price = s.price AND b.tax = s.rate
     ORDER BY 9 DESC, (abs(s.price - l.price) <= 0.00501) DESC NULLS LAST, (s.rate = l.said) DESC NULLS LAST, s.first_line
     LIMIT 1;
    CONTINUE WHEN NOT FOUND;

    ord := l.n; product_id := l.pid;
    IF g.rates = 1 OR NOT g.fits THEN
      tax_rate := g.first_rate; qty := g.all_sold; share := g.all_share;
    ELSE
      tax_rate := g.rate; qty := g.sold; share := g.share;
      v_key := l.pid || '|' || g.rate || '|' || g.price;
      v_used := v_used || jsonb_build_object(v_key, COALESCE((v_used->>v_key)::numeric, 0) + l.q);
    END IF;
    RETURN NEXT;
  END LOOP;
END;
$function$;

CREATE OR REPLACE FUNCTION public.sales_return_refund_capped(
  p_return_id text, p_tenant_id uuid, p_sale_id text, p_client_id text, p_client_total numeric)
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
  v_split  boolean;
  v_status text;
  v_paid   numeric;
BEGIN
  IF p_sale_id IS NULL OR v_refund IS NULL THEN RETURN v_refund; END IF;
  SELECT ROUND(COALESCE(s."totalAmount", 0), 2), COALESCE(s.gst_after_discount, false),
         upper(COALESCE(s."paymentStatus", '')), COALESCE(s."paidAmount", 0)
    INTO v_bill, v_marked, v_status, v_paid
    FROM public.sales s WHERE s.id = p_sale_id AND s.tenant_id = p_tenant_id;
  IF NOT FOUND THEN RETURN v_refund; END IF;
  SELECT GREATEST(v_bill - COALESCE(sum(r.total_amount), 0), 0) INTO v_left
    FROM public.sales_returns r
   WHERE r.sale_id = p_sale_id AND r.tenant_id = p_tenant_id
     AND r.deleted_at IS NULL AND r.id <> p_return_id;

  -- A returned product on more than one line of the bill (see the header).
  SELECT EXISTS (
    SELECT 1 FROM public.sale_items si
     WHERE si.sale_id = p_sale_id AND si.tenant_id = p_tenant_id AND si.deleted_at IS NULL
       AND si.product_id IN (SELECT ri.product_id FROM public.sales_return_items ri
                              WHERE ri.return_id = p_return_id AND ri.tenant_id = p_tenant_id AND ri.deleted_at IS NULL)
     GROUP BY si.product_id HAVING count(*) > 1) INTO v_split;
  IF v_marked AND NOT v_split AND v_refund - v_left > 1
     -- a till has paid already: cut. The setting reads '' once it was used on a connection: that names no return.
     AND COALESCE(NULLIF(current_setting('app.till_return', true), '') <> p_return_id, true) THEN
    RAISE EXCEPTION USING
      MESSAGE = format('This return comes to Rs %s, but only Rs %s of this bill is left to give back.',
                       to_char(v_refund, 'FM999999999990.00'), to_char(v_left, 'FM999999999990.00')),
      DETAIL  = format('Bill Rs %s, already given back Rs %s.',
                       to_char(v_bill, 'FM999999999990.00'), to_char(v_bill - v_left, 'FM999999999990.00')),
      HINT    = 'REFUND_ABOVE_BILL', ERRCODE = '23514';
  END IF;
  v_refund := LEAST(v_refund, v_left);

  -- No customer: this is cash out, now. Never more than came in.
  IF NULLIF(btrim(COALESCE(p_client_id, '')), '') IS NULL AND v_status IN ('UNPAID', 'PARTIAL', 'PENDING') THEN
    SELECT GREATEST(v_paid - COALESCE(sum(f.amount), 0), 0) INTO v_paid
      FROM public.client_refunds f
      JOIN public.sales_returns r ON r.id = f.return_id AND r.tenant_id = f.tenant_id
     WHERE r.sale_id = p_sale_id AND r.tenant_id = p_tenant_id
       AND r.deleted_at IS NULL AND f.deleted_at IS NULL AND r.id <> p_return_id;
    v_refund := LEAST(v_refund, ROUND(v_paid, 2));
  END IF;
  RETURN v_refund;
END;
$function$;

-- Which of the bill's lines a till's "product, quantity" takes: price and rate
-- groups in bill order, by the units each has left after the standing returns
-- and what this return already took (p_taken, its items so far). The group of the
-- line the till names (p_line) when it has enough left; else the first group with
-- enough left; if none has, the units are spread in order.
CREATE OR REPLACE FUNCTION public.till_return_split(
  p_tenant_id uuid, p_sale_id text, p_product_id text, p_qty numeric, p_taken jsonb, p_line integer)
RETURNS TABLE (product_name text, hsn_code text, rate numeric, tax_rate numeric, qty numeric)
LANGUAGE sql STABLE
SET search_path TO 'public'
AS $function$
-- return_own_gst_rate (20270253)
  WITH g AS (
    SELECT si.rate AS price, si.tax_rate AS tax, min(si.line_no) AS ln, sum(COALESCE(si.quantity, 0)) AS sold, array_agg(si.line_no) AS lns,
           (array_agg(si.product_name ORDER BY si.line_no))[1] AS nm, (array_agg(si.hsn_code ORDER BY si.line_no))[1] AS hs
      FROM public.sale_items si
     WHERE si.sale_id = p_sale_id AND si.tenant_id = p_tenant_id AND si.deleted_at IS NULL AND si.product_id = p_product_id
     GROUP BY 1, 2
  ), back AS (
    SELECT * FROM public.sale_units_back(p_tenant_id, p_sale_id, p_product_id, NULL, p_taken)
  ), own AS (
    SELECT g.*, COALESCE(b.units, 0) AS used
      FROM g LEFT JOIN back b ON b.price = COALESCE(g.price, 0) AND b.tax = COALESCE(g.tax, 0)
  ), spill AS ( -- returned units that match no line (an older return): taken off in order
    SELECT o.*, o.sold - o.used AS free,
           COALESCE((SELECT b.units FROM back b WHERE b.price IS NULL), 0) AS loose,
           COALESCE(sum(o.sold - o.used) OVER (ORDER BY o.ln ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS before
      FROM own o
  ), l AS (
    SELECT s.*, GREATEST(s.free - GREATEST(s.loose - s.before, 0), 0) AS lft FROM spill s
  ), one AS (
    SELECT COALESCE(min(l.ln) FILTER (WHERE p_line = ANY (l.lns)), min(l.ln)) AS ln FROM l WHERE l.lft >= p_qty
  ), w AS (
    SELECT l.*, COALESCE(sum(l.lft) OVER (ORDER BY l.ln ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS gone FROM l
  )
  SELECT w.nm, w.hs, w.price, w.tax,
         CASE WHEN one.ln IS NOT NULL THEN p_qty ELSE LEAST(w.lft, p_qty - w.gone) END
    FROM w, one
   WHERE CASE WHEN one.ln IS NOT NULL THEN w.ln = one.ln ELSE w.lft > 0 AND p_qty > w.gone END
   ORDER BY w.ln
$function$;

-- Internal: called by the return writers only (SECURITY DEFINER, as their owner).
REVOKE ALL ON FUNCTION public.sale_units_back(uuid, text, text, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sales_return_line_terms(text, uuid, text, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sales_return_refund_capped(text, uuid, text, text, numeric) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.till_return_split(uuid, text, text, numeric, jsonb, integer) FROM PUBLIC, anon, authenticated;

DO $patch$
DECLARE
  v_lines text := 'public.write_sales_return_lines(text,uuid,text,jsonb)';
  v_proc  text := 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date,numeric,text)';
  v_till  text := 'public.till_process_return(jsonb)';
  v_def   text;
  v_a     text;
  v_b     text;
  v_pair  text[];
  v_was   record;
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_lines::regprocedure) <> '3fa691a1cdc30df6b5c97d218bcf2c75' THEN
    RAISE EXCEPTION 'write_sales_return_lines is not the body 20270253 was written for';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_proc::regprocedure) NOT IN (
       '973226504d91c48160ced9aa29885a2f',   -- 20270274, neither 20270237 nor 20270240
       'd7da9d036744dbec88bf2bb9c4b379b1',   -- 20270237
       '98448836bfd57b2d4ea4e6fadd861c97',   -- 20270240
       '24d2bca49757be78a3f67a3ffbac1bc7')   -- both
  THEN
    RAISE EXCEPTION 'process_sales_return is not the body 20270253 was written for';
  END IF;

  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_till::regprocedure) <> 'e0fe3d4e4e89b6171981b7536204f63d' THEN
    RAISE EXCEPTION 'till_process_return is not the body 20270253 was written for';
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
  v_b := 'p_items, public.sales_return_refund_capped(p_id, p_tenant_id, p_sale_id, p_client_id, p_total_amount), p_reason, p_date';
  IF (length(v_def) - length(replace(v_def, v_a, ''))) / length(v_a) <> 1 THEN
    RAISE EXCEPTION 'process_sales_return anchor not found exactly once';
  END IF;
  EXECUTE replace(v_def, v_a, v_b);
  IF (SELECT ROW(proacl, proowner, provolatile, prosecdef, proconfig) FROM pg_proc WHERE oid = v_proc::regprocedure)
     IS DISTINCT FROM ROW(v_was.proacl, v_was.proowner, v_was.provolatile, v_was.prosecdef, v_was.proconfig) THEN
    RAISE EXCEPTION 'process_sales_return: grants, owner or settings changed';
  END IF;

  -- 3. a till return takes the bill's lines, not the product's first one
  v_def := pg_get_functiondef(v_till::regprocedure);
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
  IF (length(v_def) - length(replace(v_def, v_a, ''))) / length(v_a) <> 1 THEN
    RAISE EXCEPTION 'till_process_return anchor not found exactly once';
  END IF;
  v_def := replace(v_def, v_a, v_b);

  -- 4. and is cut to what the bill has left, not refused, and flagged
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
    IF (length(v_def) - length(replace(v_def, v_pair[1], ''))) / length(v_pair[1]) <> 1 THEN
      RAISE EXCEPTION 'till_process_return anchor not found exactly once: %', left(v_pair[1], 60);
    END IF;
    v_def := replace(v_def, v_pair[1], v_pair[2]);
  END LOOP;
  EXECUTE v_def;
END $patch$;

NOTIFY pgrst, 'reload schema';
