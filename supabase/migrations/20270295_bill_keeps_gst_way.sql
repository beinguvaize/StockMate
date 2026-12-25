-- ============================================================================
-- A bill keeps its own GST way, and its returns follow it
-- ============================================================================
--
-- A return was worked out by the shop's GST setting of the day it was made. Goods
-- sold at 500 plus 90 GST and returned after the shop changed to prices with GST
-- inside gave back 500; the other way round they gave back 590 for 500 paid. And a
-- bill returned in parts could come to a few paise more or less than the bill.
--
-- 1. sales.gst_mode (new, nullable): EXCLUSIVE, INCLUSIVE or NONE, the way the bill
--    was made in. A trigger fills it with the shop's setting when a bill is made and
--    when its lines, discount or total are edited. A writer that gives it itself is
--    kept. A bill made before the shop's settings were last saved (by its time or its
--    date) and sent after, stays NULL: not known. It stands aside in a restore, and
--    writes nothing but this column of the bill being saved.
-- 2. sale_gst_way(sale, tenant): the bill's way, and what was paid for its goods.
--    The way kept on the bill, always; else the way its total shows; else the shop's
--    setting, as before. No old row is written: the total is looked at when a return
--    is made.
-- 3. sales_return_refund_total goes by it. The return that brings back the last of
--    a bill closes on what was paid for the goods less the live returns before it, when
--    that is within a rupee of its own figure: a rounding, not a wrong price.
--    Delivery and service charges are not paid back.
--
-- As before: a bill from before the GST-after-discount rule in a shop with GST, a
-- return without a bill, a bill whose lines do not explain its total.
--
-- Before or after 20270253, which holds the figure of this function to the bill and
-- gives each returned line its own rate: neither changes the other's bodies.
-- Not touched: process_sale, edit_sale, process_sales_return, write_sales_return_lines,
-- the ledger and the P&L (they go by the shop's setting, as before).
--
-- After 20270294. One statement: all of it or nothing.
-- Undo: supabase/tests/bill_keeps_gst_way_undo.sql
-- ============================================================================
DO $patch$
BEGIN
  PERFORM set_config('lock_timeout', '5s', true);
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.sales_return_refund_total(text,uuid,text,numeric)')) IS DISTINCT FROM '5ac5a7ff71c1c0bc08745cdc5f1d6132' THEN
    RAISE EXCEPTION '20270295: sales_return_refund_total is not the body 20270294 leaves; nothing changed';
  END IF;
  IF to_regprocedure('public.sale_gst_way(text,uuid)') IS NOT NULL OR to_regprocedure('public.tg_sales_gst_mode()') IS NOT NULL
     OR EXISTS (SELECT 1 FROM pg_attribute WHERE attrelid = 'public.sales'::regclass AND attname = 'gst_mode' AND NOT attisdropped) THEN
    RAISE EXCEPTION '20270295: a part of it is here already; nothing changed';
  END IF;

  ALTER TABLE public.sales ADD COLUMN gst_mode text
    CONSTRAINT sales_gst_mode_known CHECK (gst_mode IN ('EXCLUSIVE', 'INCLUSIVE', 'NONE'));
  COMMENT ON COLUMN public.sales.gst_mode IS 'The GST way the bill was made in (20270295). NULL: not known.';

  EXECUTE $def$
CREATE FUNCTION public.sale_gst_way(p_sale_id text, p_tenant_id uuid)
 RETURNS TABLE(way text, paid numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  -- bill_keeps_gst_way (20270295). way: the GST way the bill was made in. paid: what the
  -- customer paid for its goods, delivery and service charges left out; NULL when the
  -- bill's lines do not explain its total.
  WITH s AS (
    SELECT sa.id, sa.gst_mode, COALESCE(sa.gst_after_discount, false) AS flag, sa."totalAmount" AS total,
           GREATEST(ROUND(COALESCE(sa.discount, 0), 2), 0) AS d,
           CASE WHEN jsonb_typeof(sa.items) = 'array' THEN jsonb_array_length(sa.items) END AS n_items,
           upper(COALESCE((SELECT bp.tax_mode FROM public.business_profile bp WHERE bp.tenant_id = sa.tenant_id LIMIT 1), 'EXCLUSIVE')) AS shop,
           -- only these can hold a charge that is on no line
           (upper(COALESCE(sa.delivery_method, '')) = 'DELIVERY'
             OR upper(COALESCE((SELECT to_jsonb(t) ->> 'business_type' FROM public.tenants t WHERE t.id = sa.tenant_id), '')) = 'RESTAURANT') AS may_charge
      FROM public.sales sa
     WHERE sa.id = p_sale_id AND sa.tenant_id = p_tenant_id
  ), l AS (
    SELECT count(*) AS n, COALESCE(sum(si.line_total), 0) AS goods,
           COALESCE(sum((COALESCE(si.line_total, 0) - COALESCE(sh.share, 0)) * GREATEST(COALESCE(si.tax_rate, 0), 0) / 100.0), 0) AS gst
      FROM public.sale_items si
      LEFT JOIN public.sale_order_discount_shares(p_sale_id) sh ON sh.line_no = si.line_no
     WHERE si.sale_id = p_sale_id AND si.tenant_id = p_tenant_id AND si.deleted_at IS NULL
  ), a AS (
    SELECT s.*, l.n, ROUND(l.goods - LEAST(s.d, l.goods), 2) AS plain, ROUND(l.goods - LEAST(s.d, l.goods) + l.gst, 2) AS on_top
      FROM s, l
  ), w AS (
    SELECT a.*,
           COALESCE(a.gst_mode,
             -- Not kept on the bill: does the total say it? Without a possible charge it is the goods to the
             -- paisa (GST inside) or goods and GST to the paisa (on top). A charge only adds: then a total a
             -- rupee or more below goods and GST had its GST inside, and nothing shows GST on top.
             CASE WHEN NOT a.flag OR a.on_top - a.plain < 1 THEN NULL
                  WHEN abs(a.total - a.plain) <= 0.01 THEN 'INCLUSIVE'
                  WHEN a.may_charge AND a.total > a.plain AND a.on_top - a.total >= 1 THEN 'INCLUSIVE'
                  WHEN NOT a.may_charge AND abs(a.total - a.on_top) <= 0.01 THEN 'EXCLUSIVE' END,
             a.shop) AS way
      FROM a
  )
  SELECT w.way,
         CASE WHEN w.n > 0 AND w.n = w.n_items AND w.total >= p.v - 0.01 AND (w.flag OR w.way = 'NONE') THEN p.v END
    FROM w, LATERAL (SELECT CASE WHEN w.flag AND w.way NOT IN ('INCLUSIVE', 'NONE') THEN w.on_top ELSE w.plain END AS v) p;
$function$
$def$;
  REVOKE ALL ON FUNCTION public.sale_gst_way(text, uuid) FROM PUBLIC, anon;
  GRANT EXECUTE ON FUNCTION public.sale_gst_way(text, uuid) TO authenticated, service_role;

  EXECUTE $def$
CREATE FUNCTION public.tg_sales_gst_mode()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
  v_shop text;
  v_since timestamptz;
BEGIN
  IF public.is_restoring() THEN RETURN NEW; END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.gst_mode IS NOT NULL THEN RETURN NEW; END IF;   -- the writer says it
  ELSIF NEW.gst_mode IS DISTINCT FROM OLD.gst_mode THEN
    RETURN NEW;
  END IF;
  SELECT upper(bp.tax_mode), bp.updated_at INTO v_shop, v_since
    FROM public.business_profile bp WHERE bp.tenant_id = NEW.tenant_id LIMIT 1;
  v_shop := COALESCE(v_shop, 'EXCLUSIVE');
  -- Made before the shop's settings were last saved and sent after it, or marked in a way
  -- that does not fit the setting now: not known, better than wrong.
  NEW.gst_mode := CASE WHEN TG_OP = 'INSERT' AND (NEW.sold_at < v_since
                         OR left(NEW.date, 10) < to_char(v_since AT TIME ZONE 'Asia/Kolkata', 'YYYY-MM-DD')) THEN NULL
                       WHEN v_shop IN ('INCLUSIVE', 'EXCLUSIVE', 'NONE')
                        AND (v_shop <> 'NONE') = COALESCE(NEW.gst_after_discount, false) THEN v_shop END;
  RETURN NEW;
END
$function$
$def$;
  REVOKE ALL ON FUNCTION public.tg_sales_gst_mode() FROM PUBLIC, anon, authenticated;
  CREATE TRIGGER trg_sales_gst_mode_new BEFORE INSERT ON public.sales
    FOR EACH ROW EXECUTE FUNCTION public.tg_sales_gst_mode();
  CREATE TRIGGER trg_sales_gst_mode_edit BEFORE UPDATE ON public.sales
    FOR EACH ROW WHEN (OLD.items IS DISTINCT FROM NEW.items OR OLD."totalAmount" IS DISTINCT FROM NEW."totalAmount"
                    OR OLD.discount IS DISTINCT FROM NEW.discount OR OLD.gst_after_discount IS DISTINCT FROM NEW.gst_after_discount)
    EXECUTE FUNCTION public.tg_sales_gst_mode();

  EXECUTE $def$
CREATE OR REPLACE FUNCTION public.sales_return_refund_total(p_return_id text, p_tenant_id uuid, p_sale_id text, p_client_total numeric)
 RETURNS numeric
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $function$
  WITH f AS (
    SELECT COALESCE(bool_or(COALESCE(sa.gst_after_discount, false)), false) AS on_,
           GREATEST(ROUND(COALESCE(max(sa.discount), 0), 2), 0) AS d
      FROM public.sales sa
     WHERE p_sale_id IS NOT NULL AND sa.id = p_sale_id AND sa.tenant_id = p_tenant_id
  ), g AS (
    -- no_gst_return_discount (20270294): the bill's goods, without delivery or service charges
    SELECT COALESCE(sum(b.line_total), 0) AS goods
      FROM public.sale_items b
     WHERE p_sale_id IS NOT NULL AND b.sale_id = p_sale_id AND b.tenant_id = p_tenant_id AND b.deleted_at IS NULL
  ), m AS (
    -- bill_keeps_gst_way (20270295): the way the bill was made in, not the shop's setting today
    SELECT max(w.way) AS mode, max(w.paid) AS paid FROM public.sale_gst_way(p_sale_id, p_tenant_id) w
  ), l AS (
    SELECT count(*) AS n,
           sum(COALESCE(si.line_total, 0)) AS gross,
           sum(COALESCE(si.line_total, 0) - COALESCE(si.discount_share, 0)) AS net,
           sum(CASE WHEN COALESCE(si.tax_rate, 0) > 0
                    THEN (COALESCE(si.line_total, 0) - COALESCE(si.discount_share, 0)) * (si.tax_rate / 100.0)
                    ELSE 0 END) AS gst_on_top
      FROM public.sales_return_items si
     WHERE si.return_id = p_return_id AND si.tenant_id = p_tenant_id AND si.deleted_at IS NULL
  ), e AS (
    -- the live returns before this one
    SELECT r.id, r.total_amount
      FROM public.sales_returns r
     WHERE p_sale_id IS NOT NULL AND r.sale_id = p_sale_id AND r.tenant_id = p_tenant_id
       AND r.deleted_at IS NULL AND r.id <> p_return_id
  ), c AS (
    -- With this return everything on the bill is back: it closes on what was paid for the
    -- goods less what went back before, so the parts add up to the bill to the paisa.
    SELECT m.paid IS NOT NULL AND l.n > 0 AND NOT EXISTS (
             SELECT 1
               FROM (SELECT b.product_id, sum(COALESCE(b.quantity, 0)) AS sold
                       FROM public.sale_items b
                      WHERE b.sale_id = p_sale_id AND b.tenant_id = p_tenant_id AND b.deleted_at IS NULL
                      GROUP BY 1) s
              WHERE s.product_id IS NULL
                 OR s.sold > 0.0005 + COALESCE((
                      SELECT sum(ri.quantity) FROM public.sales_return_items ri
                       WHERE ri.tenant_id = p_tenant_id AND ri.deleted_at IS NULL AND ri.product_id = s.product_id
                         AND (ri.return_id = p_return_id OR ri.return_id IN (SELECT e.id FROM e))), 0)
           ) AS closes,
           GREATEST(m.paid - COALESCE((SELECT sum(e.total_amount) FROM e), 0), 0) AS rest
      FROM m, l
  ), r AS (
    SELECT CASE
             -- a shop without GST: the units returned, less their part by value of the bill's discount
             WHEN NOT f.on_ AND m.mode = 'NONE' AND f.d > 0 AND g.goods > 0 AND l.n > 0
               THEN ROUND(l.gross - LEAST(f.d, g.goods) * l.gross / g.goods, 2)
             WHEN NOT f.on_ OR l.n = 0 THEN p_client_total
             WHEN m.mode IN ('INCLUSIVE', 'NONE') THEN ROUND(l.net, 2)
             ELSE ROUND(l.net, 2) + ROUND(l.gst_on_top, 2)
           END AS own
      FROM f, g, m, l
  )
  -- the last of the bill: roundings of up to a rupee are settled here; more is not a
  -- rounding (a wrong price, one line for units of two rates) and stays what it is
  SELECT CASE WHEN c.closes AND abs(r.own - c.rest) <= 1 THEN c.rest ELSE r.own END
    FROM r, c;
$function$
$def$;

  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.sale_gst_way(text,uuid)')) IS DISTINCT FROM 'e65b3fa817d0a4b18898e938faed7af2' THEN
    RAISE EXCEPTION '20270295: sale_gst_way did not come out as expected; nothing changed';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.tg_sales_gst_mode()')) IS DISTINCT FROM '61116b9dc1b0cefc72947ecda49590f7' THEN
    RAISE EXCEPTION '20270295: tg_sales_gst_mode did not come out as expected; nothing changed';
  END IF;
  IF (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.sales_return_refund_total(text,uuid,text,numeric)')) IS DISTINCT FROM '194399b196f7d7688afd23fc77d9e1d6' THEN
    RAISE EXCEPTION '20270295: sales_return_refund_total did not come out as expected; nothing changed';
  END IF;
END
$patch$;
