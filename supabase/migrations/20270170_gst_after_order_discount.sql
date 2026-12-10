-- GST on an EXCLUSIVE bill is worked out after the bill's discount
-- ============================================================================
--
-- THE FAULT
--   On a shop whose prices are before GST (tax_mode EXCLUSIVE) the POS added
--   GST on the full line value and then took the order discount off the
--   total. The discount never reduced the taxable value, so output GST was
--   charged and booked on money the customer was never asked for.
--
--   The server read GST the same way: sale_gst_amount takes
--   sale_items.line_total (quantity x rate) x rate, and the order discount
--   (sales.discount) appears nowhere in it. The GL, the P&L and GSTR-3B all
--   read sale_gst_amount, so all three carried the extra GST.
--
-- THE RULE (new bills only)
--   An order discount given on the bill reduces the taxable value. It is
--   spread over the bill's lines in proportion to each line's value
--   (quantity x rate), each share rounded to the paisa, and the last line
--   (highest line_no) takes what rounding leaves, so the shares add up to the
--   discount exactly. GST on each line is then worked out on
--   line value - its share.
--
--   The bill says which rule its total was worked out by:
--   sales.gst_after_discount. Only a client that works the total out this
--   way sets it (p_gst_after_discount on process_sale and edit_sale). Every
--   row that exists today is false, every client that does not send the
--   parameter (older phone builds, desktop builds, bills already waiting in
--   an offline queue) gets false, and for false nothing changes: the share
--   is 0 and every function below returns exactly what it returned before.
--   No existing row is rewritten.
--
--   Only EXCLUSIVE uses the shares. INCLUSIVE and NONE are unchanged.
--
-- WHAT CHANGES
--   1. sales.gst_after_discount boolean DEFAULT false. Nullable on purpose:
--      shop restore (_restore_from) inserts every column from the backup
--      file, and a file made before this column existed carries none, so
--      the value arrives NULL. NULL reads as false everywhere.
--   2. sale_order_discount_shares(sale): each line's share of the discount
--      (0 for every line of an unflagged bill). The one definition.
--   3. sale_gst_amount: EXCLUSIVE line GST on line_total - share.
--      Same signature, same clamp. GL (gl_post_sales) and P&L
--      (get_pl_ranged) call it, so both follow.
--   4. gst_outward_rows (behind get_gstr3b_outward and get_gstr1_outward):
--      its per-line spread over rates uses the same share, so by_rate and
--      GSTR-1 still agree with the bill's GST; GSTR-1's HSN table weighs
--      lines by their net value. Patched by pattern.
--   5. process_sale and edit_sale take p_gst_after_discount boolean DEFAULT
--      false and store it. The old signatures are DROPPED (a new parameter
--      makes a new overload; leaving the old one makes every call "not
--      unique"). Callers that do not send it resolve to the new function
--      through the default. Grants copied from the old signatures.
--
-- Patched by anchor, each anchor asserted to occur exactly once, against
-- the md5 of the body read from production and DEV on 9 Dec 2026 (identical
-- on both), so this refuses to apply over a body it was not written for.

ALTER TABLE public.sales
  ADD COLUMN IF NOT EXISTS gst_after_discount boolean DEFAULT false;

COMMENT ON COLUMN public.sales.gst_after_discount IS
  'true: the order discount (sales.discount) reduces the taxable value and GST '
  'is worked out after it (EXCLUSIVE shops; see sale_order_discount_shares). '
  'false: the old rule, GST on the full line value. Set only by process_sale / '
  'edit_sale from p_gst_after_discount.';

-- ---------------------------------------------------------------------------
-- 2. Each line's share of the order discount
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.sale_order_discount_shares(p_sale_id text)
RETURNS TABLE (line_no integer, share numeric)
LANGUAGE sql STABLE
SET search_path = public
AS $function$
  WITH s AS (
    SELECT COALESCE(sa.gst_after_discount, false) AS on_,
           GREATEST(ROUND(COALESCE(sa.discount, 0), 2), 0) AS d
      FROM public.sales sa
     WHERE sa.id = p_sale_id
     LIMIT 1
  ), l AS (
    SELECT si.line_no, COALESCE(si.line_total, 0) AS lt
      FROM public.sale_items si
     WHERE si.sale_id = p_sale_id AND si.deleted_at IS NULL
  ), t AS (
    SELECT COALESCE(sum(lt), 0) AS tot, max(line_no) AS last FROM l
  ), sh AS (
    -- Never more than the lines are worth.
    SELECT l.line_no, l.lt, t.last,
           CASE WHEN s.on_ AND s.d > 0 AND t.tot > 0 THEN LEAST(s.d, t.tot) ELSE 0 END AS d,
           t.tot
      FROM l CROSS JOIN t LEFT JOIN s ON true
  ), r AS (
    SELECT sh.line_no, sh.last, sh.d,
           CASE WHEN sh.d = 0 THEN 0 ELSE ROUND(sh.d * sh.lt / sh.tot, 2) END AS part
      FROM sh
  )
  SELECT r.line_no,
         CASE WHEN r.d = 0 THEN 0
              WHEN r.line_no = r.last
                THEN r.d - COALESCE((SELECT sum(o.part) FROM r o WHERE o.line_no <> r.last), 0)
              ELSE r.part END
    FROM r;
$function$;

COMMENT ON FUNCTION public.sale_order_discount_shares(text) IS
  'Each sale line''s share of the bill''s order discount: in proportion to '
  'quantity x rate, rounded to the paisa, the last line takes the remainder. '
  '0 for every line unless sales.gst_after_discount. Read by sale_gst_amount '
  'and gst_outward_rows; the web (lib/orderDiscount.js) and phone '
  '(order_discount.dart) split it the same way.';

REVOKE ALL ON FUNCTION public.sale_order_discount_shares(text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sale_order_discount_shares(text) TO authenticated, service_role;

-- ---------------------------------------------------------------------------
-- 3. sale_gst_amount: EXCLUSIVE GST after the share
-- ---------------------------------------------------------------------------
DO $pre$
BEGIN
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.sale_gst_amount(text,text,numeric)'))
     IS DISTINCT FROM '3b37d2a18847b07c9407cacc6954cde0' THEN
    RAISE EXCEPTION 'sale_gst_amount is not the body this was written against; re-read it before applying';
  END IF;
END
$pre$;

CREATE OR REPLACE FUNCTION public.sale_gst_amount(
  p_sale_id  text,
  p_tax_mode text,
  p_total    numeric
)
RETURNS numeric LANGUAGE sql STABLE
AS $function$
  WITH raw AS (
    SELECT ROUND(COALESCE(SUM(
      CASE WHEN upper(COALESCE(p_tax_mode,'EXCLUSIVE')) = 'NONE' THEN 0
           WHEN COALESCE(si.tax_rate,0) > 0 THEN
        CASE WHEN upper(COALESCE(p_tax_mode,'EXCLUSIVE')) = 'INCLUSIVE'
             THEN si.line_total - si.line_total / (1 + (si.tax_rate / 100.0))
             -- gst_after_order_discount (20270170): the line's share of the
             -- order discount comes off before GST. 0 on every bill that
             -- was not made by that rule, so those are unchanged.
             ELSE (si.line_total - COALESCE(sh.share, 0)) * (si.tax_rate / 100.0)
        END
      ELSE 0 END), 0), 2) AS g
    FROM public.sale_items si
    LEFT JOIN public.sale_order_discount_shares(p_sale_id) sh ON sh.line_no = si.line_no
    WHERE si.sale_id = p_sale_id AND si.deleted_at IS NULL
  )
  -- The clamp the ledger always had and the P&L never did. GST larger than the
  -- bill, or negative, means the line data is wrong; posting zero is the
  -- ledger's long-standing choice and is now BOTH surfaces' choice.
  SELECT CASE WHEN raw.g < 0 OR raw.g > COALESCE(p_total, 0) THEN 0 ELSE raw.g END
    FROM raw;
$function$;

COMMENT ON FUNCTION public.sale_gst_amount(text, text, numeric) IS
  'The single definition of how much output GST is contained in a sale. Called '
  'by gl_post_sales, get_pl_ranged and get_gstr3b_outward. EXCLUSIVE: GST on '
  'line value less the line''s share of the order discount when the bill was '
  'made by that rule (sales.gst_after_discount). Do not inline this rule anywhere else.';

-- ---------------------------------------------------------------------------
-- 4, 5. Patch gst_outward_rows, get_gstr1_outward, process_sale, edit_sale
-- ---------------------------------------------------------------------------
DO $patch$
DECLARE
  v_def text;
  v_old regprocedure;

  -- Replace an anchor that must occur exactly once.
  -- (inline: count = (len(def) - len(def without anchor)) / len(anchor))
  a text; b text; n int;
BEGIN
  ---------------------------------------------------------------- GSTR-3B / GSTR-1
  -- get_gstr3b_outward and get_gstr1_outward read gst_outward_rows (20270149),
  -- whose per-line spread over rates mirrors sale_gst_amount's line
  -- expression. It takes the same share off, so by_lines still holds on a
  -- discounted bill and 3.1 / by_rate / GSTR-1 agree with the books.
  -- Whitespace-tolerant patterns; each must match exactly once.
  v_old := to_regprocedure('public.gst_outward_rows(uuid,date,date)');
  IF v_old IS NULL OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_old) <> '1323637728da0af4eacf6eff94580351' THEN
    RAISE EXCEPTION 'gst_outward_rows is missing or not the body this was written against';
  END IF;
  v_def := pg_get_functiondef(v_old);

  a := 'COALESCE\(si\.line_total, 0\) AS line_total,';
  n := (SELECT count(*) FROM regexp_matches(v_def, a, 'g'));
  IF n <> 1 THEN RAISE EXCEPTION 'gst_outward_rows pattern 1 found % times', n; END IF;
  v_def := regexp_replace(v_def, a, 'COALESCE(si.line_total, 0) - COALESCE(sh.share, 0) AS line_total,');

  a := 'ELSE si\.line_total \* \(si\.tax_rate / 100\.0\) END(\s+)ELSE 0 END AS g';
  n := (SELECT count(*) FROM regexp_matches(v_def, a, 'g'));
  IF n <> 1 THEN RAISE EXCEPTION 'gst_outward_rows pattern 2 found % times', n; END IF;
  v_def := regexp_replace(v_def, a, 'ELSE (si.line_total - COALESCE(sh.share, 0)) * (si.tax_rate / 100.0) END\1ELSE 0 END AS g');

  a := '(ON d\.kind = ''SALE'' AND si\.sale_id = d\.id AND si\.tenant_id = p_tenant_id AND si\.deleted_at IS NULL)';
  n := (SELECT count(*) FROM regexp_matches(v_def, a, 'g'));
  IF n <> 1 THEN RAISE EXCEPTION 'gst_outward_rows pattern 3 found % times', n; END IF;
  v_def := regexp_replace(v_def, a, E'\\1\n       -- gst_after_order_discount (20270170): the share sale_gst_amount takes off.\n       LEFT JOIN LATERAL (SELECT x.share FROM public.sale_order_discount_shares(d.id) x\n                           WHERE x.line_no = si.line_no) sh ON true');
  EXECUTE v_def;   -- same signature: replaced in place, grants kept

  v_old := to_regprocedure('public.get_gstr1_outward(uuid,date,date)');
  IF v_old IS NULL OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_old) <> '45c870d4f383102f71b2f6c1b8887417' THEN
    RAISE EXCEPTION 'get_gstr1_outward is missing or not the body this was written against';
  END IF;
  v_def := pg_get_functiondef(v_old);

  -- Table 12 (HSN) spreads each rate row over its lines by value: net value.
  a := 'sum\(COALESCE\(si\.line_total, 0\)\) AS lt,';
  n := (SELECT count(*) FROM regexp_matches(v_def, a, 'g'));
  IF n <> 1 THEN RAISE EXCEPTION 'get_gstr1_outward pattern 1 found % times', n; END IF;
  v_def := regexp_replace(v_def, a, 'sum(COALESCE(si.line_total, 0) - COALESCE(sh.share, 0)) AS lt,');

  a := '(JOIN bills b ON b\.doc_id = si\.sale_id)';
  n := (SELECT count(*) FROM regexp_matches(v_def, a, 'g'));
  IF n <> 1 THEN RAISE EXCEPTION 'get_gstr1_outward pattern 2 found % times', n; END IF;
  v_def := regexp_replace(v_def, a, E'\\1\n      LEFT JOIN LATERAL (SELECT x.share FROM public.sale_order_discount_shares(si.sale_id) x\n                          WHERE x.line_no = si.line_no) sh ON true');
  EXECUTE v_def;

  ---------------------------------------------------------------- process_sale
  v_old := to_regprocedure('public.process_sale(text,text,jsonb,numeric,text,text,text,uuid,uuid,text,uuid,text,text,numeric,numeric,timestamp with time zone,text,text)');
  IF v_old IS NULL OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_old) <> '3179a79fed7271da57ae796ee44da899' THEN
    RAISE EXCEPTION 'process_sale is missing or not the body this was written against';
  END IF;
  v_def := pg_get_functiondef(v_old);

  a := $a$p_bill_series text DEFAULT NULL::text)$a$;
  b := $b$p_bill_series text DEFAULT NULL::text, p_gst_after_discount boolean DEFAULT false)$b$;
  n := (length(v_def) - length(replace(v_def, a, ''))) / length(a);
  IF n <> 1 THEN RAISE EXCEPTION 'process_sale anchor 1 found % times', n; END IF;
  v_def := replace(v_def, a, b);

  a := $a$location_id, discount, sold_at, bill_no
  ) VALUES ($a$;
  b := $b$location_id, discount, sold_at, bill_no, gst_after_discount
  ) VALUES ($b$;
  n := (length(v_def) - length(replace(v_def, a, ''))) / length(a);
  IF n <> 1 THEN RAISE EXCEPTION 'process_sale anchor 2 found % times', n; END IF;
  v_def := replace(v_def, a, b);

  a := $a$    v_bill_no
  );$a$;
  b := $b$    v_bill_no,
    -- gst_after_order_discount (20270170): which rule the total was worked out by.
    COALESCE(p_gst_after_discount, false)
  );$b$;
  n := (length(v_def) - length(replace(v_def, a, ''))) / length(a);
  IF n <> 1 THEN RAISE EXCEPTION 'process_sale anchor 3 found % times', n; END IF;
  v_def := replace(v_def, a, b);

  EXECUTE v_def;   -- a new overload (one more parameter)
  EXECUTE 'DROP FUNCTION ' || v_old::text;
  REVOKE ALL ON FUNCTION public.process_sale(text,text,jsonb,numeric,text,text,text,uuid,uuid,text,uuid,text,text,numeric,numeric,timestamp with time zone,text,text,boolean) FROM PUBLIC, anon;
  GRANT EXECUTE ON FUNCTION public.process_sale(text,text,jsonb,numeric,text,text,text,uuid,uuid,text,uuid,text,text,numeric,numeric,timestamp with time zone,text,text,boolean) TO authenticated, service_role;

  ---------------------------------------------------------------- edit_sale
  v_old := to_regprocedure('public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid)');
  IF v_old IS NULL OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = v_old) <> '2ddf44a6ce52040f8437ba91e4846174' THEN
    RAISE EXCEPTION 'edit_sale is missing or not the body this was written against';
  END IF;
  v_def := pg_get_functiondef(v_old);

  a := $a$p_tenant_id uuid DEFAULT NULL::uuid)$a$;
  b := $b$p_tenant_id uuid DEFAULT NULL::uuid, p_gst_after_discount boolean DEFAULT false)$b$;
  n := (length(v_def) - length(replace(v_def, a, ''))) / length(a);
  IF n <> 1 THEN RAISE EXCEPTION 'edit_sale anchor 1 found % times', n; END IF;
  v_def := replace(v_def, a, b);

  -- The edited total is worked out by the editing client's rule, so the flag
  -- follows the edit (an older client sends nothing: false, its own rule).
  a := $a$"shopId" = p_shop_id, date = v_eff_date
  WHERE id = p_id AND tenant_id = v_tenant_id;$a$;
  b := $b$"shopId" = p_shop_id, date = v_eff_date,
    gst_after_discount = COALESCE(p_gst_after_discount, false)
  WHERE id = p_id AND tenant_id = v_tenant_id;$b$;
  n := (length(v_def) - length(replace(v_def, a, ''))) / length(a);
  IF n <> 1 THEN RAISE EXCEPTION 'edit_sale anchor 2 found % times', n; END IF;
  v_def := replace(v_def, a, b);

  EXECUTE v_def;
  EXECUTE 'DROP FUNCTION ' || v_old::text;
  REVOKE ALL ON FUNCTION public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean) FROM PUBLIC, anon;
  GRANT EXECUTE ON FUNCTION public.edit_sale(text,jsonb,numeric,text,text,numeric,text,text,uuid,uuid,boolean) TO authenticated, service_role;

  -- Exactly one of each left.
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'process_sale') <> 1
     OR (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'edit_sale') <> 1 THEN
    RAISE EXCEPTION 'process_sale / edit_sale overloads left behind';
  END IF;
END
$patch$;

NOTIFY pgrst, 'reload schema';
