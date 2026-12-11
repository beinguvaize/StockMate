-- 20270171_gst_discount_followups
--
-- Follow-ups to 20270170 (GST after the order discount). Every change reads
-- sales.gst_after_discount, so a bill made before that rule keeps exactly
-- the figures it has today; nothing already stored is rewritten.
--
--   1. INCLUSIVE shops. A flagged bill's order discount (inclusive of GST)
--      comes off each line, in the same split sale_order_discount_shares
--      gives, BEFORE the GST is taken out of the line:
--        gst = (line - share) - (line - share) / (1 + rate)
--      so the bill drops by exactly the discount and its taxable value and
--      GST drop with it. sale_gst_amount, gst_outward_rows (GSTR-3B and the
--      GSTR-1 rate rows built on it) agree.
--
--   2. Returns from a flagged bill. Each return line records its share of
--      the bill's order discount (sales_return_items.discount_share, the
--      product's share per unit sold x units returned) and the GST rate the
--      bill charged on that product. The return's GST is worked out on the
--      line value less that share, in either tax mode, and the refund
--      (sales_returns.total_amount) is set by the server from the same
--      figures: what the customer paid for those units. Returns of bills
--      made before the rule are recorded exactly as before.
--
--   3. Cost. sale_gst_amount, gst_outward_rows and get_gstr1_outward only
--      call sale_order_discount_shares for a bill that is flagged AND has a
--      discount, once per bill, instead of once per line of every bill.
--
-- New column is NULLABLE with no default: shop restore (_restore_from)
-- populates rows from backup files that do not carry it, and NULL reads as 0.

ALTER TABLE public.sales_return_items
  ADD COLUMN IF NOT EXISTS discount_share numeric;

COMMENT ON COLUMN public.sales_return_items.discount_share IS
  'This return line''s part of the original bill''s order discount (20270171). '
  'Set only for returns of bills with gst_after_discount; NULL = none.';

-- ---------------------------------------------------------------------------
-- 1 + 3. sale_gst_amount: INCLUSIVE uses the share; shares only when needed.
-- ---------------------------------------------------------------------------
DO $guard$
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.sale_gst_amount(text,text,numeric)'::regprocedure)
     <> 'c6b9244a598df24c5ef3fb5fa42f8e19' THEN
    RAISE EXCEPTION 'sale_gst_amount changed since 20270170; re-anchor 20270171';
  END IF;
END $guard$;

CREATE OR REPLACE FUNCTION public.sale_gst_amount(p_sale_id text, p_tax_mode text, p_total numeric)
 RETURNS numeric
 LANGUAGE sql
 STABLE
AS $function$
  -- gst_discount_followups (20270171)
  WITH f AS (
    -- Only a bill made by the gst_after_order_discount rule, with a discount,
    -- has shares; every other bill skips the shares call entirely.
    SELECT COALESCE(bool_or(COALESCE(sa.gst_after_discount, false) AND COALESCE(sa.discount, 0) > 0), false) AS on_
      FROM public.sales sa
     WHERE sa.id = p_sale_id
  ), sh AS MATERIALIZED (
    SELECT x.line_no, x.share
      FROM public.sale_order_discount_shares(p_sale_id) x
     WHERE (SELECT f.on_ FROM f)
  ), raw AS (
    SELECT ROUND(COALESCE(SUM(
      CASE WHEN upper(COALESCE(p_tax_mode,'EXCLUSIVE')) = 'NONE' THEN 0
           WHEN COALESCE(si.tax_rate,0) > 0 THEN
        -- The line's share of the order discount comes off first (0 on every
        -- bill not made by that rule): EXCLUSIVE adds GST on what is left,
        -- INCLUSIVE takes GST out of what is left.
        CASE WHEN upper(COALESCE(p_tax_mode,'EXCLUSIVE')) = 'INCLUSIVE'
             THEN (si.line_total - COALESCE(sh.share, 0))
                  - (si.line_total - COALESCE(sh.share, 0)) / (1 + (si.tax_rate / 100.0))
             ELSE (si.line_total - COALESCE(sh.share, 0)) * (si.tax_rate / 100.0)
        END
      ELSE 0 END), 0), 2) AS g
    FROM public.sale_items si
    LEFT JOIN sh ON sh.line_no = si.line_no
    WHERE si.sale_id = p_sale_id AND si.deleted_at IS NULL
  )
  -- The clamp the ledger always had and the P&L never did. GST larger than the
  -- bill, or negative, means the line data is wrong; posting zero is the
  -- ledger's long-standing choice and is now BOTH surfaces' choice.
  SELECT CASE WHEN raw.g < 0 OR raw.g > COALESCE(p_total, 0) THEN 0 ELSE raw.g END
    FROM raw;
$function$;

-- ---------------------------------------------------------------------------
-- 2. sales_return_gst_amount: GST on the line value less its discount share.
-- ---------------------------------------------------------------------------
DO $guard$
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.sales_return_gst_amount(text,uuid,text,numeric)'::regprocedure)
     <> '46ad7a812ff657661ccd7cf77368a1ad' THEN
    RAISE EXCEPTION 'sales_return_gst_amount changed; re-anchor 20270171';
  END IF;
END $guard$;

CREATE OR REPLACE FUNCTION public.sales_return_gst_amount(p_return_id text, p_tenant_id uuid, p_tax_mode text, p_total numeric)
 RETURNS numeric
 LANGUAGE sql
 STABLE
AS $function$
  -- gst_discount_followups (20270171): discount_share is the line's part of
  -- the original bill's order discount (NULL = none), so a return of a
  -- discounted bill reverses the GST that bill actually charged.
  WITH raw AS (
    SELECT ROUND(COALESCE(SUM(
      CASE WHEN upper(COALESCE(p_tax_mode,'EXCLUSIVE')) = 'NONE' THEN 0
           -- The rate BILLED on this line, recorded at the time of return.
           -- Not products."taxRate", which is whatever the slab happens to be
           -- today and may have changed since the invoice was raised.
           WHEN COALESCE(si.tax_rate,0) > 0 THEN
        CASE WHEN upper(COALESCE(p_tax_mode,'EXCLUSIVE')) = 'INCLUSIVE'
             THEN (si.line_total - COALESCE(si.discount_share, 0))
                  - (si.line_total - COALESCE(si.discount_share, 0)) / (1 + (si.tax_rate / 100.0))
             ELSE (si.line_total - COALESCE(si.discount_share, 0)) * (si.tax_rate / 100.0)
        END
      ELSE 0 END), 0), 2) AS g
    FROM public.sales_return_items si
    WHERE si.return_id = p_return_id AND si.deleted_at IS NULL
  )
  SELECT CASE WHEN raw.g < 0 OR raw.g > COALESCE(p_total, 0) THEN 0 ELSE raw.g END
    FROM raw;
$function$;

-- ---------------------------------------------------------------------------
-- 2. write_sales_return_lines: a return of a flagged bill records the bill's
--    rate and the returned units' share of its discount.
-- ---------------------------------------------------------------------------
DO $guard$
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.write_sales_return_lines(text,uuid,text,jsonb)'::regprocedure)
     <> '19a191dd93d678f8c7093e521cd0f8aa' THEN
    RAISE EXCEPTION 'write_sales_return_lines changed; re-anchor 20270171';
  END IF;
END $guard$;

CREATE OR REPLACE FUNCTION public.write_sales_return_lines(p_return_id text, p_tenant_id uuid, p_sale_id text, p_items jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
-- gst_discount_followups (20270171)
DECLARE
  v_on boolean := false;
BEGIN
  IF jsonb_typeof(p_items) IS DISTINCT FROM 'array' THEN RETURN; END IF;

  -- A bill made by the gst_after_order_discount rule (20270170): its return
  -- lines carry the GST rate the bill charged and their part of its order
  -- discount, so the return gives back what the customer paid for them.
  IF p_sale_id IS NOT NULL THEN
    SELECT COALESCE(sa.gst_after_discount, false) INTO v_on
      FROM public.sales sa
     WHERE sa.id = p_sale_id AND sa.tenant_id = p_tenant_id;
    v_on := COALESCE(v_on, false);
  END IF;

  BEGIN
  DELETE FROM public.sales_return_items WHERE return_id = p_return_id;

  INSERT INTO public.sales_return_items
    (tenant_id, return_id, line_no, product_id, product_name, hsn_code,
     quantity, rate, tax_rate, cess_rate, cost_price, discount_share)
  SELECT p_tenant_id, p_return_id, s.ord::int,
    prod.id,
    s.it->>'name',
    nullif(trim(coalesce(s.it->>'hsn', '')), ''),
    s.quantity, s.rate,
    CASE WHEN sl.product_id IS NOT NULL THEN sl.tax_rate ELSE s.tax_rate END,
    s.cess_rate,
    COALESCE(
      (SELECT c.unit_cost FROM public.sale_batch_consumption c
        WHERE c.sale_id = p_sale_id AND c.product_id = prod.id AND c.deleted_at IS NULL
        ORDER BY c.created_at LIMIT 1),
      prod."costPrice",
      0),
    -- The product's share of the bill's discount per unit sold, times the
    -- units returned; never more than the line is worth.
    CASE WHEN sl.product_id IS NOT NULL AND sl.qty > 0 AND sl.share > 0
         THEN LEAST(ROUND(s.quantity * sl.share / sl.qty, 2), s.quantity * s.rate) END
  FROM (
    SELECT e.ord, e.it,
      CASE WHEN (e.it->>'quantity') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN (e.it->>'quantity')::numeric END AS quantity,
      CASE WHEN (e.it->>'rate') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN (e.it->>'rate')::numeric END AS rate,
      CASE WHEN coalesce(e.it->>'taxRate', '0') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN coalesce(e.it->>'taxRate', '0')::numeric ELSE 0 END AS tax_rate,
      CASE WHEN coalesce(e.it->>'cess', '0') ~ '^[0-9]+(\.[0-9]+)?$'
           THEN coalesce(e.it->>'cess', '0')::numeric ELSE 0 END AS cess_rate
    FROM jsonb_array_elements(p_items) WITH ORDINALITY AS e(it, ord)
  ) s
  LEFT JOIN public.products prod
    ON prod.id = (s.it->>'id') AND prod.tenant_id = p_tenant_id
  LEFT JOIN (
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
  WHERE (s.it->>'name') IS NOT NULL
    AND s.quantity IS NOT NULL AND s.rate IS NOT NULL AND s.quantity > 0;

  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'write_sales_return_lines failed for return % (tenant %): %',
      p_return_id, p_tenant_id, SQLERRM;
  END;
END;
$function$;

-- ---------------------------------------------------------------------------
-- 2. The refund of a return from a flagged bill, from its recorded lines:
--    the line value less its discount share, plus GST in an EXCLUSIVE shop
--    (INCLUSIVE prices already hold it). Any other return: the figure the
--    till sent, exactly as before. The till shows the same sum first
--    (src/lib/returnRefund.js, mobile_app/lib/core/utils/return_refund.dart).
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sales_return_refund_total(p_return_id text, p_tenant_id uuid, p_sale_id text, p_client_total numeric)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  WITH f AS (
    SELECT COALESCE(bool_or(COALESCE(sa.gst_after_discount, false)), false) AS on_
      FROM public.sales sa
     WHERE p_sale_id IS NOT NULL AND sa.id = p_sale_id AND sa.tenant_id = p_tenant_id
  ), m AS (
    SELECT upper(COALESCE((SELECT bp.tax_mode FROM public.business_profile bp
                            WHERE bp.tenant_id = p_tenant_id LIMIT 1), 'EXCLUSIVE')) AS mode
  ), l AS (
    SELECT count(*) AS n,
           sum(COALESCE(si.line_total, 0) - COALESCE(si.discount_share, 0)) AS net,
           sum(CASE WHEN COALESCE(si.tax_rate, 0) > 0
                    THEN (COALESCE(si.line_total, 0) - COALESCE(si.discount_share, 0)) * (si.tax_rate / 100.0)
                    ELSE 0 END) AS gst_on_top
      FROM public.sales_return_items si
     WHERE si.return_id = p_return_id AND si.tenant_id = p_tenant_id AND si.deleted_at IS NULL
  )
  SELECT CASE
           WHEN NOT f.on_ OR l.n = 0 THEN p_client_total
           WHEN m.mode IN ('INCLUSIVE', 'NONE') THEN ROUND(l.net, 2)
           ELSE ROUND(l.net, 2) + ROUND(l.gst_on_top, 2)
         END
    FROM f, m, l;
$function$;

REVOKE ALL ON FUNCTION public.sales_return_refund_total(text, uuid, text, numeric) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sales_return_refund_total(text, uuid, text, numeric) TO authenticated, service_role;

-- process_sales_return: the stored refund comes from sales_return_refund_total.
DO $patch$
DECLARE
  v_def text;
  v_old text := E'    p_id, p_tenant_id, p_sale_id, p_invoice_id, p_client_id, p_client_name,\n    p_items, p_total_amount, p_reason, p_date\n  );';
  v_new text := E'    p_id, p_tenant_id, p_sale_id, p_invoice_id, p_client_id, p_client_name,\n    -- gst_discount_followups (20270171): a flagged bill''s refund is worked\n    -- out from the lines just written; any other is the till''s figure.\n    p_items, public.sales_return_refund_total(p_id, p_tenant_id, p_sale_id, p_total_amount), p_reason, p_date\n  );';
BEGIN
  SELECT pg_get_functiondef(p.oid) INTO v_def FROM pg_proc p
   WHERE p.oid = 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date)'::regprocedure;
  IF (SELECT md5(prosrc) FROM pg_proc
       WHERE oid = 'public.process_sales_return(text,uuid,text,text,text,text,jsonb,numeric,text,date)'::regprocedure)
     NOT IN ('cb00f6568e719f12a796a04d407223f3',   -- prod
             '3d396a1da525a715e4fc1ab24437ec11')   -- dev (no 20270161 void guard)
  THEN
    RAISE EXCEPTION 'process_sales_return changed; re-anchor 20270171';
  END IF;
  IF (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'process_sales_return anchor not found exactly once';
  END IF;
  EXECUTE replace(v_def, v_old, v_new);
END $patch$;

-- ---------------------------------------------------------------------------
-- 1 + 2 + 3. gst_outward_rows (GSTR-3B, and GSTR-1 built on it).
-- ---------------------------------------------------------------------------
DO $patch$
DECLARE
  v_def text;
  a text[][] := ARRAY[
    -- a flag per document: SALE flagged with a discount
    [E's.day AS doc_date, s.bill_no\n      FROM (SELECT s0.*,',
     E's.day AS doc_date, s.bill_no,\n           (COALESCE(s.gst_after_discount, false) AND COALESCE(s.discount, 0) > 0) AS disc_on\n      FROM (SELECT s0.*,'],
    [E'r.date::date, NULL::text\n      FROM public.sales_returns r',
     -- a return: whether its bill was made by the rule (its lines then
     -- carry the bill's own rate, see write_sales_return_lines)
     E'r.date::date, NULL::text, COALESCE(os.gst_after_discount, false)\n      FROM public.sales_returns r'],
    [E'       LEFT JOIN LATERAL (SELECT x.share FROM public.sale_order_discount_shares(d.id) x\n                           WHERE x.line_no = si.line_no) sh ON true',
     -- only a flagged bill with a discount calls the shares function; a
     -- qual on d.disc_on alone is a one-time filter, so other bills skip it
     E'       LEFT JOIN LATERAL (SELECT x.share FROM public.sale_order_discount_shares(d.id) x\n                           WHERE d.disc_on AND x.line_no = si.line_no) sh ON true'],
    -- INCLUSIVE sale line: GST out of the line less its share
    [E'                       THEN si.line_total - si.line_total / (1 + (si.tax_rate / 100.0))\n                       ELSE (si.line_total - COALESCE(sh.share, 0)) * (si.tax_rate / 100.0) END',
     E'                       THEN (si.line_total - COALESCE(sh.share, 0)) - (si.line_total - COALESCE(sh.share, 0)) / (1 + (si.tax_rate / 100.0))\n                       ELSE (si.line_total - COALESCE(sh.share, 0)) * (si.tax_rate / 100.0) END'],
    -- return lines: value and GST less the recorded discount share
    -- (a return of a flagged bill has its rate from the bill, not the blob)
    [E'    SELECT d.id, d.kind, si.tax_rate, COALESCE(si.cess_rate, 0), COALESCE(si.line_total, 0),\n           si.tax_rate IS NULL\n             OR (jsonb_typeof(d.items)',
     E'    SELECT d.id, d.kind, si.tax_rate, COALESCE(si.cess_rate, 0), COALESCE(si.line_total, 0) - COALESCE(si.discount_share, 0),\n           si.tax_rate IS NULL\n             OR (NOT d.disc_on AND jsonb_typeof(d.items)'],
    [E'                       THEN si.line_total - si.line_total / (1 + (si.tax_rate / 100.0))\n                       ELSE si.line_total * (si.tax_rate / 100.0) END',
     E'                       THEN (si.line_total - COALESCE(si.discount_share, 0)) - (si.line_total - COALESCE(si.discount_share, 0)) / (1 + (si.tax_rate / 100.0))\n                       ELSE (si.line_total - COALESCE(si.discount_share, 0)) * (si.tax_rate / 100.0) END']
  ];
  i int;
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.gst_outward_rows(uuid,date,date)'::regprocedure)
     <> 'c6480189a28798c823e82ec91e328959' THEN
    RAISE EXCEPTION 'gst_outward_rows changed; re-anchor 20270171';
  END IF;
  SELECT pg_get_functiondef('public.gst_outward_rows(uuid,date,date)'::regprocedure) INTO v_def;
  FOR i IN 1 .. array_length(a, 1) LOOP
    IF (length(v_def) - length(replace(v_def, a[i][1], ''))) / length(a[i][1]) <> 1 THEN
      RAISE EXCEPTION 'gst_outward_rows anchor % not found exactly once', i;
    END IF;
    v_def := replace(v_def, a[i][1], a[i][2]);
  END LOOP;
  EXECUTE v_def;
END $patch$;

-- ---------------------------------------------------------------------------
-- 3. get_gstr1_outward: HSN lines take shares once per flagged bill.
-- ---------------------------------------------------------------------------
DO $patch$
DECLARE
  v_def text;
  v_old text := E'      LEFT JOIN LATERAL (SELECT x.share FROM public.sale_order_discount_shares(si.sale_id) x\n                          WHERE x.line_no = si.line_no) sh ON true';
  v_new text := E'      -- gst_discount_followups (20270171): shares once per flagged bill.\n      LEFT JOIN (SELECT b2.doc_id, x.line_no, x.share\n                   FROM bills b2\n                   JOIN public.sales s2 ON s2.id = b2.doc_id AND s2.tenant_id = p_tenant_id\n                    AND COALESCE(s2.gst_after_discount, false) AND COALESCE(s2.discount, 0) > 0\n                   CROSS JOIN LATERAL public.sale_order_discount_shares(b2.doc_id) x) sh\n             ON sh.doc_id = si.sale_id AND sh.line_no = si.line_no';
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = 'public.get_gstr1_outward(uuid,date,date)'::regprocedure)
     <> 'c284cef2ce9add3e936b8280284a8baf' THEN
    RAISE EXCEPTION 'get_gstr1_outward changed; re-anchor 20270171';
  END IF;
  SELECT pg_get_functiondef('public.get_gstr1_outward(uuid,date,date)'::regprocedure) INTO v_def;
  IF (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old) <> 1 THEN
    RAISE EXCEPTION 'get_gstr1_outward anchor not found exactly once';
  END IF;
  EXECUTE replace(v_def, v_old, v_new);
END $patch$;
