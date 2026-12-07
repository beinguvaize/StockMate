-- GST from what each bill saved: purchases (ITC), GSTR-1, and Ask AI
-- ============================================================================
--
-- get_gstr3b_outward (20270147) fixed the sales side of GSTR-3B. Three places
-- still guessed:
--   * input tax credit: the phone took 18% of every paid purchase from a
--     registered supplier; ai_gst_input took 18% of every purchase.
--   * GSTR-1: web and phone read the INV-<sale> row that process_sale writes
--     for a credit bill as if it were the bill (it carries no GST, or a stray
--     one), and the phone read nothing else.
--   * ai_gst_screen_check rebuilt "the GSTR-3B figure" from sales.items with
--     a missing rate read as 18%; the screen has not worked that way since
--     20270147.
--
-- WHAT THIS ADDS (new functions; no existing signature changes):
--   gst_shop_settings(shop)        the shop's tax mode, state, time zone and
--                                  GSTIN, read once for every GST function.
--   gst_outward_rows(shop, from, to)
--                                  get_gstr3b_outward's rule, unchanged, as
--                                  rows: one per bill or return, one per bill
--                                  per rate. Internal: no caller may run it.
--   get_gstr1_outward(shop, from, to)
--                                  GSTR-1 per bill from those rows, so its
--                                  totals less returns are GSTR-3B 3.1.
--   get_gstr3b_inward(shop, from, to)
--                                  GSTR-3B section 4 from the tax each
--                                  purchase line saved. Read by web and phone.
-- WHAT THIS REPLACES (same signatures, bodies only):
--   get_gstr3b_outward             now the aggregate of gst_outward_rows; the
--                                  answer is the same to the paisa (the local
--                                  test compares old and new on every case).
--   ai_gst_input                   reads get_gstr3b_inward: no 18%.
--   ai_gst_screen_check            reads get_gstr3b_outward for screen_gst.
--
-- INPUT TAX: purchases store tax per line (purchases is line grain; bill_id
-- groups a bill). process_purchase saves CGST/SGST/IGST, the taxable value,
-- the rate and its verdict itc_eligible (purchase_line_tax_verdict) on every
-- line entered with tax. The ledger posts NO input GST: gl_post_purchase_row
-- debits Inventory with the whole line total. So the only record of input tax
-- is what the line saved, and that is what is read, in this order:
--   SAVED         saved CGST/SGST/IGST, as saved.
--   RATE          no saved amounts but a saved rate: the rate on the saved
--                 taxable value (else backed out of the line total), CGST/SGST
--                 unless the supplier's and the shop's GSTIN states differ.
--   NOT RECORDED  nothing saved: no tax, counted with its value. Never 18%.
-- Credit only where the line's saved itc_eligible says so; a line from before
-- that column is eligible when the shop is on regular GST and the supplier has
-- a valid GSTIN, the verdict's own rule. Purchase returns dated in the period
-- reverse their line's tax in proportion to the value returned; a return of a
-- line with nothing saved is counted, not netted.
--
-- Read-only. New functions are SECURITY DEFINER with the strict shop check,
-- signed-in callers only; the two internal helpers are closed to every caller
-- role. md5 guards on every body this reads or replaces.

DO $pre$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    -- (signature, md5(prosrc) on production and dev, 6 Dec 2026)
    ('sale_gst_amount(text,text,numeric)', '3b37d2a18847b07c9407cacc6954cde0'),
    ('sales_return_gst_amount(text,uuid,text,numeric)', '46ad7a812ff657661ccd7cf77368a1ad'),
    ('current_tenant_id()', '34bfde680ebbf1e57e3012958da3cb7b'),
    ('is_global_admin()', 'c515c03a8dc4a1c4f9a8f95b2df9db6a'),
    ('ai_owner_tenant()', '2a7f44fe86a4e59afe1bf195d85e2b4e'),
    ('ai_countable(timestamp with time zone,text,text)', 'ddebbe56ffb2dee4de9253673cd06799'),
    -- replaced below
    ('get_gstr3b_outward(uuid,date,date)', 'ce487d50cbb8c3458e5257ee812e606a'),
    ('ai_gst_input(date,date)', 'd4d95e83c751ebf0701c0e52847fcb00'),
    ('ai_gst_screen_check(date,date)', '3e8a695555985b97347eb90a337a7970')
  ) AS t(sig, src_md5) LOOP
    IF to_regprocedure('public.' || r.sig) IS NULL
       OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.' || r.sig)) <> r.src_md5 THEN
      RAISE EXCEPTION '% is missing or not the body this was written against; re-read it before applying', r.sig;
    END IF;
  END LOOP;
  FOR r IN SELECT * FROM (VALUES
    ('gst_shop_settings', 'gst_shop_settings(uuid)'),
    ('gst_outward_rows', 'gst_outward_rows(uuid,date,date)'),
    ('get_gstr1_outward', 'get_gstr1_outward(uuid,date,date)'),
    ('get_gstr3b_inward', 'get_gstr3b_inward(uuid,date,date)')
  ) AS t(name, sig) LOOP
    IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = r.name
                AND oid IS DISTINCT FROM to_regprocedure('public.' || r.sig)) THEN
      RAISE EXCEPTION 'another % signature exists; drop it first', r.name;
    END IF;
  END LOOP;
END
$pre$;

-- ---------------------------------------------------------------------------
-- The shop's GST settings, as get_gstr3b_outward has read them since 20270147.
CREATE OR REPLACE FUNCTION public.gst_shop_settings(p_tenant_id uuid)
RETURNS TABLE (tax_mode text, state text, tz text, gst_no text)
LANGUAGE plpgsql
STABLE
SET search_path = public
AS $fn$
#variable_conflict use_column
DECLARE
  v_mode  text;
  v_state text;
  v_tz    text;
  v_gst   text;
BEGIN
  -- The tax mode as the ledger reads it (gl_post_sales), the shop's state, its
  -- time zone (a stored instant is counted on the shop's own day) and GSTIN.
  SELECT COALESCE(bp.tax_mode, 'EXCLUSIVE'), lower(btrim(COALESCE(bp.state, ''))), btrim(COALESCE(bp.timezone, '')),
         upper(regexp_replace(COALESCE(bp.gst_no, ''), '\s', '', 'g'))
    INTO v_mode, v_state, v_tz, v_gst
    FROM public.business_profile bp
   WHERE bp.tenant_id = p_tenant_id
   ORDER BY bp.deleted_at NULLS FIRST
   LIMIT 1;
  v_mode := COALESCE(v_mode, 'EXCLUSIVE');
  v_state := COALESCE(v_state, '');
  v_gst := COALESCE(v_gst, '');
  IF v_tz IS NULL OR NOT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name = v_tz) THEN
    v_tz := 'Asia/Kolkata';
  END IF;
  RETURN QUERY SELECT v_mode, v_state, v_tz, v_gst;
END
$fn$;

-- ---------------------------------------------------------------------------
-- get_gstr3b_outward's rule as rows. The CTE chain is 20270147's, word for
-- word, with four things carried along for GSTR-1: the bill's own day, its
-- invoice number, the party's name and GSTIN.
--   rec = 'BILL'  one per bill or return in the period, every source
--                 (src = INVOICE / STORED / LINES are counted; the rest are
--                 the unknown and no-GST-shop sets).
--   rec = 'ROW'   one per counted bill or return per rate (rate NULL when the
--                 bill saved an amount with no lines to spread it over), with
--                 its GSTR-3B section (sec 'a' or 'c'). Unsigned: sgn says.
CREATE OR REPLACE FUNCTION public.gst_outward_rows(p_tenant_id uuid, p_from date, p_to date)
RETURNS TABLE (
  rec text, kind text, doc_id text, sgn integer, src text, total numeric,
  n bigint, any_missing boolean, any_cess boolean, graw numeric, gbook numeric, g numeric,
  inter boolean, b2b boolean, pstate text, pstate_label text, by_lines boolean,
  taxable_b numeric, cgst_b numeric, igst_b numeric,
  doc_date date, invoice_no text, party_name text, party_gstin text,
  rate numeric, taxable numeric, tax numeric, cgst numeric, igst numeric, sgst numeric, sec text)
LANGUAGE plpgsql
STABLE
SET search_path = public
AS $fn$
#variable_conflict use_column
DECLARE
  v_mode  text;
  v_state text;
  v_tz    text;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  SELECT s.tax_mode, s.state, s.tz INTO v_mode, v_state, v_tz FROM public.gst_shop_settings(p_tenant_id) s;

  RETURN QUERY
  WITH docs AS (
    SELECT 'SALE'::text AS kind, s.id, 1 AS sgn, COALESCE(s."totalAmount", 0) AS total,
           s.tax AS stored_tax, s.items, s."shopId" AS client_id, s."customerInfo" AS ci,
           s.day AS doc_date, s.bill_no
      FROM (SELECT s0.*,
                   CASE
                     WHEN s0.date ~ '^\d{4}-\d{2}-\d{2}$' THEN s0.date::date
                     WHEN s0.date ~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?\s*(Z|z|[+-]\d{2}(:?\d{2})?)$'
                       THEN (s0.date::timestamptz AT TIME ZONE v_tz)::date
                     WHEN s0.date ~ '^\d{4}-\d{2}-\d{2}[T ]' THEN left(s0.date, 10)::date
                   END AS day
              FROM public.sales s0
             WHERE s0.tenant_id = p_tenant_id
               AND s0.deleted_at IS NULL
               AND s0.voided_at IS NULL
               -- The ledger's exclusion set (gl_post_sales, get_pl_ranged).
               AND upper(COALESCE(s0.status, ''))          NOT IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
               AND upper(COALESCE(s0."paymentStatus", '')) NOT IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
               AND left(s0.date, 10) BETWEEN to_char(p_from - 1, 'YYYY-MM-DD') AND to_char(p_to + 1, 'YYYY-MM-DD')) s
     WHERE s.day BETWEEN p_from AND p_to
    UNION ALL
    SELECT 'RETURN', r.id, -1, COALESCE(r.total_amount, 0),
           NULL::numeric, r.items, COALESCE(os."shopId", r.client_id), os."customerInfo",
           r.date::date, NULL::text
      FROM public.sales_returns r
      LEFT JOIN public.sales os ON os.id = r.sale_id AND os.tenant_id = r.tenant_id
     WHERE r.tenant_id = p_tenant_id
       AND r.deleted_at IS NULL
       AND r.date BETWEEN p_from AND p_to
  ), party AS (
    SELECT d.*,
           lower(btrim(COALESCE(NULLIF(btrim(c.state), ''), NULLIF(btrim(d.ci->>'state'), ''), ''))) AS pstate,
           -- 3.2's place of supply: the invoice's own when it saved one.
           COALESCE(NULLIF(btrim(fi.place_of_supply), ''), NULLIF(btrim(c.state), ''),
                    NULLIF(btrim(d.ci->>'state'), '')) AS pstate_label,
           COALESCE(upper(regexp_replace(COALESCE(NULLIF(btrim(c.gstin), ''), NULLIF(btrim(c.gst_no), ''),
                                                  NULLIF(btrim(d.ci->>'gstin'), ''), NULLIF(btrim(d.ci->>'gst_no'), ''), ''),
                                         '\s', '', 'g'))
                    ~ '^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z][0-9A-Z]Z[0-9A-Z]$', false) AS b2b,
           upper(regexp_replace(COALESCE(NULLIF(btrim(c.gstin), ''), NULLIF(btrim(c.gst_no), ''),
                                         NULLIF(btrim(d.ci->>'gstin'), ''), NULLIF(btrim(d.ci->>'gst_no'), ''), ''),
                                '\s', '', 'g')) AS party_gstin,
           COALESCE(NULLIF(btrim(c.name), ''), NULLIF(btrim(d.ci->>'name'), '')) AS party_name,
           COALESCE(NULLIF(btrim(fi.invoice_number), ''), NULLIF(btrim(d.bill_no), ''), d.id) AS invoice_no,
           fi.id IS NOT NULL AS has_fi,
           COALESCE(fi.cgst_amount, 0) AS fi_cgst, COALESCE(fi.sgst_amount, 0) AS fi_sgst,
           COALESCE(fi.igst_amount, 0) AS fi_igst, fi.taxable_amount AS fi_taxable,
           COALESCE(fi.is_interstate, false) AS fi_inter
      FROM docs d
      LEFT JOIN public.clients c ON c.id = d.client_id AND c.tenant_id = p_tenant_id
      LEFT JOIN LATERAL (
        SELECT i.id, i.cgst_amount, i.sgst_amount, i.igst_amount, i.taxable_amount, i.is_interstate, i.place_of_supply,
               i.invoice_number
          FROM public.invoices i
         WHERE d.kind = 'SALE' AND i.tenant_id = p_tenant_id AND i.sale_id = d.id
           AND i.deleted_at IS NULL
           AND i.id <> 'INV-' || d.id
           AND COALESCE(i.cgst_amount, 0) + COALESCE(i.sgst_amount, 0) + COALESCE(i.igst_amount, 0) > 0
         ORDER BY i.created_at DESC NULLS LAST, i.id
         LIMIT 1) fi ON true
  ), lines AS (
    -- One row per stored line, with sale_gst_amount's own line expression
    -- (before it rounds per bill), used only to spread a bill over its rates.
    SELECT d.id AS doc_id, d.kind, si.tax_rate, COALESCE(si.cess_rate, 0) AS cess_rate,
           COALESCE(si.line_total, 0) AS line_total,
           si.tax_rate IS NULL
             OR (jsonb_typeof(d.items) = 'array' AND d.items -> (si.line_no - 1) IS NOT NULL
                 AND COALESCE(d.items -> (si.line_no - 1) ->> 'taxRate',
                              d.items -> (si.line_no - 1) ->> 'tax_rate') IS NULL) AS rate_missing,
           CASE WHEN upper(v_mode) = 'NONE' THEN 0
                WHEN COALESCE(si.tax_rate, 0) > 0 THEN
                  CASE WHEN upper(v_mode) = 'INCLUSIVE'
                       THEN si.line_total - si.line_total / (1 + (si.tax_rate / 100.0))
                       ELSE si.line_total * (si.tax_rate / 100.0) END
                ELSE 0 END AS g
      FROM docs d
      JOIN public.sale_items si
        ON d.kind = 'SALE' AND si.sale_id = d.id AND si.tenant_id = p_tenant_id AND si.deleted_at IS NULL
    UNION ALL
    SELECT d.id, d.kind, si.tax_rate, COALESCE(si.cess_rate, 0), COALESCE(si.line_total, 0),
           si.tax_rate IS NULL
             OR (jsonb_typeof(d.items) = 'array' AND d.items -> (si.line_no - 1) IS NOT NULL
                 AND COALESCE(d.items -> (si.line_no - 1) ->> 'taxRate',
                              d.items -> (si.line_no - 1) ->> 'tax_rate') IS NULL),
           CASE WHEN upper(v_mode) = 'NONE' THEN 0
                WHEN COALESCE(si.tax_rate, 0) > 0 THEN
                  CASE WHEN upper(v_mode) = 'INCLUSIVE'
                       THEN si.line_total - si.line_total / (1 + (si.tax_rate / 100.0))
                       ELSE si.line_total * (si.tax_rate / 100.0) END
                ELSE 0 END
      FROM docs d
      JOIN public.sales_return_items si
        ON d.kind = 'RETURN' AND si.return_id = d.id AND si.tenant_id = p_tenant_id AND si.deleted_at IS NULL
  ), la AS (
    SELECT kind, doc_id, count(*) AS n, bool_or(rate_missing) AS any_missing,
           bool_or(cess_rate > 0) AS any_cess, ROUND(sum(g), 2) AS graw
      FROM lines GROUP BY kind, doc_id
  ), cls AS (
    SELECT p.*, la.n, COALESCE(la.any_missing, false) AS any_missing, COALESCE(la.any_cess, false) AS any_cess,
           la.graw, b.gbook,
           CASE
             WHEN upper(v_mode) = 'NONE' THEN 'NO_GST_SHOP'
             WHEN p.has_fi THEN 'INVOICE'
             WHEN p.stored_tax IS NOT NULL AND p.stored_tax >= 0 AND p.stored_tax <= p.total THEN 'STORED'
             WHEN la.n IS NULL THEN 'UNKNOWN_NO_LINES'
             WHEN la.any_missing THEN 'UNKNOWN_RATE'
             WHEN b.gbook = 0 AND la.graw <> 0 THEN 'UNKNOWN_GST_ABOVE_BILL'
             ELSE 'LINES'
           END AS src
      FROM party p
      LEFT JOIN la ON la.kind = p.kind AND la.doc_id = p.id
      CROSS JOIN LATERAL (SELECT CASE
          WHEN p.kind = 'SALE' THEN public.sale_gst_amount(p.id, v_mode, p.total)
          ELSE public.sales_return_gst_amount(p.id, p_tenant_id, v_mode, p.total) END AS gbook) b
  ), bill AS (
    -- One row per counted bill or return, unsigned: its GST, split and taxable.
    SELECT c.*, t.g, t.inter,
           CASE WHEN c.src = 'INVOICE' THEN c.fi_cgst WHEN t.inter THEN 0 ELSE ROUND(t.g / 2, 2) END AS cgst_b,
           CASE WHEN c.src = 'INVOICE' THEN c.fi_igst WHEN t.inter THEN t.g ELSE 0 END AS igst_b,
           CASE WHEN c.src = 'INVOICE' AND COALESCE(c.fi_taxable, 0) > 0 THEN c.fi_taxable ELSE c.total - t.g END AS taxable_b,
           -- Spread over line rates only when the lines carry this same GST.
           (c.n IS NOT NULL AND NOT c.any_missing AND c.graw = t.g AND c.src IN ('LINES', 'STORED')) AS by_lines
      FROM cls c
      CROSS JOIN LATERAL (SELECT
          CASE c.src WHEN 'INVOICE' THEN c.fi_cgst + c.fi_sgst + c.fi_igst
                     WHEN 'STORED' THEN c.stored_tax
                     ELSE c.gbook END AS g,
          CASE WHEN c.src = 'INVOICE' THEN (c.fi_igst > 0 OR c.fi_inter)
               ELSE (v_state <> '' AND c.pstate <> '' AND c.pstate <> v_state) END AS inter) t
     WHERE c.src IN ('INVOICE', 'STORED', 'LINES')
  ), rr AS (
    SELECT l.doc_id, l.kind, l.tax_rate AS rate, sum(l.line_total) AS lt, sum(l.g) AS g
      FROM lines l
      JOIN bill b ON b.kind = l.kind AND b.id = l.doc_id AND b.by_lines
     GROUP BY l.doc_id, l.kind, l.tax_rate
  ), rk AS (
    SELECT rr.*, row_number() OVER (PARTITION BY rr.kind, rr.doc_id
                                    ORDER BY (rr.rate > 0) DESC, rr.lt DESC, rr.rate DESC) = 1 AS main,
           ROUND(rr.g, 2) AS tax_pre
      FROM rr
  ), rated AS (
    -- Every rate but the bill's main one, rounded; the main one takes what is left.
    SELECT k.kind, k.doc_id, k.rate, k.main,
           k.tax_pre AS tax,
           CASE WHEN upper(v_mode) = 'INCLUSIVE' THEN k.lt - k.tax_pre ELSE k.lt END AS taxable,
           CASE WHEN b.inter THEN 0 ELSE ROUND(k.tax_pre / 2, 2) END AS cgst
      FROM rk k JOIN bill b ON b.kind = k.kind AND b.id = k.doc_id
     WHERE NOT k.main
  ), rows_ AS (
    SELECT b.kind, b.id AS doc_id, b.sgn, b.inter, b.b2b, b.pstate, b.pstate_label, x.rate,
           x.taxable, x.tax, x.cgst,
           CASE WHEN b.inter THEN x.tax ELSE 0 END AS igst,
           x.tax - x.cgst - CASE WHEN b.inter THEN x.tax ELSE 0 END AS sgst
      FROM bill b
      CROSS JOIN LATERAL (
        SELECT r.rate, r.taxable, r.tax, r.cgst FROM rated r WHERE r.kind = b.kind AND r.doc_id = b.id
        UNION ALL
        SELECT k.rate,
               b.taxable_b - COALESCE((SELECT sum(r.taxable) FROM rated r WHERE r.kind = b.kind AND r.doc_id = b.id), 0),
               b.g - COALESCE((SELECT sum(r.tax) FROM rated r WHERE r.kind = b.kind AND r.doc_id = b.id), 0),
               b.cgst_b - COALESCE((SELECT sum(r.cgst) FROM rated r WHERE r.kind = b.kind AND r.doc_id = b.id), 0)
          FROM rk k WHERE k.kind = b.kind AND k.doc_id = b.id AND k.main
      ) x
     WHERE b.by_lines
    UNION ALL
    -- A saved amount with no lines to spread it over: one row, rate unknown.
    SELECT b.kind, b.id, b.sgn, b.inter, b.b2b, b.pstate, b.pstate_label, NULL::numeric,
           b.taxable_b, b.g, b.cgst_b, b.igst_b, b.g - b.cgst_b - b.igst_b
      FROM bill b
     WHERE NOT b.by_lines
  ), sec AS (
    SELECT r.*,
           CASE WHEN r.rate IS NULL THEN (CASE WHEN r.tax <> 0 THEN 'a' ELSE 'c' END)
                WHEN r.rate > 0 THEN 'a' ELSE 'c' END AS sec
      FROM rows_ r
  )
  SELECT 'BILL'::text, c.kind, c.id, c.sgn, c.src, c.total,
         c.n, c.any_missing, c.any_cess, c.graw, c.gbook, b.g,
         b.inter, c.b2b, c.pstate, c.pstate_label, b.by_lines,
         b.taxable_b, b.cgst_b, b.igst_b,
         c.doc_date, c.invoice_no, c.party_name, c.party_gstin,
         NULL::numeric, NULL::numeric, NULL::numeric, NULL::numeric, NULL::numeric, NULL::numeric, NULL::text
    FROM cls c
    LEFT JOIN bill b ON b.kind = c.kind AND b.id = c.id
  UNION ALL
  SELECT 'ROW'::text, s.kind, s.doc_id, s.sgn, NULL::text, NULL::numeric,
         NULL::bigint, NULL::boolean, NULL::boolean, NULL::numeric, NULL::numeric, NULL::numeric,
         s.inter, s.b2b, s.pstate, s.pstate_label, NULL::boolean,
         NULL::numeric, NULL::numeric, NULL::numeric,
         NULL::date, NULL::text, NULL::text, NULL::text,
         s.rate, s.taxable, s.tax, s.cgst, s.igst, s.sgst, s.sec
    FROM sec s;
END
$fn$;

-- ---------------------------------------------------------------------------
-- GSTR-3B outward: the same answer as 20270147, now read from the rows above.
CREATE OR REPLACE FUNCTION public.get_gstr3b_outward(p_tenant_id uuid, p_from date, p_to date)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $fn$
DECLARE
  v_mode  text;
  v_state text;
  v_out   jsonb;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_from > p_to THEN
    RAISE EXCEPTION 'GSTR3B_PERIOD_INVALID: the period must start on or before its end (got % to %)', p_from, p_to
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  SELECT s.tax_mode, s.state INTO v_mode, v_state FROM public.gst_shop_settings(p_tenant_id) s;

  WITH r AS MATERIALIZED (
    SELECT * FROM public.gst_outward_rows(p_tenant_id, p_from, p_to)
  ), cls AS (
    SELECT * FROM r WHERE r.rec = 'BILL'
  ), bill AS (
    SELECT * FROM cls WHERE cls.src IN ('INVOICE', 'STORED', 'LINES')
  ), sec AS (
    SELECT * FROM r WHERE r.rec = 'ROW'
  ), cnt AS (
    SELECT src, kind, count(*) AS n, sum(total) AS value, sum(COALESCE(graw, 0)) AS lines_gst
      FROM cls GROUP BY src, kind
  )
  SELECT jsonb_build_object(
    'period_from', p_from,
    'period_to', p_to,
    'tax_mode', upper(v_mode),
    'shop_state_set', v_state <> '',
    'section3_1', jsonb_build_object(
      'a', (SELECT jsonb_build_object(
              'taxable', ROUND(COALESCE(sum(sgn * taxable), 0), 2),
              'igst', ROUND(COALESCE(sum(sgn * igst), 0), 2),
              'cgst', ROUND(COALESCE(sum(sgn * cgst), 0), 2),
              'sgst', ROUND(COALESCE(sum(sgn * sgst), 0), 2),
              'cess', 0)
              FROM sec WHERE sec = 'a'),
      'b', jsonb_build_object('taxable', 0, 'igst', 0, 'cgst', 0, 'sgst', 0, 'cess', 0),
      'c', (SELECT jsonb_build_object(
              'taxable', ROUND(COALESCE(sum(sgn * taxable), 0), 2),
              'igst', 0, 'cgst', 0, 'sgst', 0, 'cess', 0)
              FROM sec WHERE sec = 'c'),
      'd', jsonb_build_object('taxable', 0, 'igst', 0, 'cgst', 0, 'sgst', 0, 'cess', 0),
      'e', jsonb_build_object('taxable', 0, 'igst', 0, 'cgst', 0, 'sgst', 0, 'cess', 0)),
    'section3_2', COALESCE((SELECT jsonb_agg(jsonb_build_object(
              'place_of_supply', q.label, 'taxable', q.taxable, 'igst', q.igst, 'bills', q.bills) ORDER BY q.label)
              FROM (SELECT min(pstate_label) AS label,
                           ROUND(sum(sgn * taxable), 2) AS taxable, ROUND(sum(sgn * igst), 2) AS igst,
                           count(DISTINCT doc_id) FILTER (WHERE kind = 'SALE') AS bills
                      FROM sec WHERE sec = 'a' AND inter AND NOT b2b
                     GROUP BY lower(pstate_label)) q), '[]'::jsonb),
    'by_rate', COALESCE((SELECT jsonb_agg(jsonb_build_object(
              'rate', q.rate, 'taxable', q.taxable, 'igst', q.igst, 'cgst', q.cgst, 'sgst', q.sgst,
              'bills', q.bills, 'returns', q.returns) ORDER BY q.rate NULLS LAST)
              FROM (SELECT trim_scale(rate) AS rate,
                           ROUND(sum(sgn * taxable), 2) AS taxable, ROUND(sum(sgn * igst), 2) AS igst,
                           ROUND(sum(sgn * cgst), 2) AS cgst, ROUND(sum(sgn * sgst), 2) AS sgst,
                           count(DISTINCT doc_id) FILTER (WHERE kind = 'SALE') AS bills,
                           count(DISTINCT doc_id) FILTER (WHERE kind = 'RETURN') AS returns
                      FROM sec GROUP BY trim_scale(rate)) q), '[]'::jsonb),
    'counts', jsonb_build_object(
      'bills', (SELECT count(*) FROM cls WHERE kind = 'SALE'),
      'bills_read', (SELECT count(*) FROM cls WHERE kind = 'SALE' AND src IN ('INVOICE', 'STORED')),
      'bills_derived', (SELECT count(*) FROM cls WHERE kind = 'SALE' AND src = 'LINES'),
      'returns', (SELECT count(*) FROM cls WHERE kind = 'RETURN'),
      'returns_counted', (SELECT count(*) FROM bill WHERE kind = 'RETURN'),
      'stored_differs_from_lines', (SELECT count(*) FROM bill
                                     WHERE kind = 'SALE' AND src = 'STORED' AND n IS NOT NULL
                                       AND NOT any_missing AND graw <> g),
      'cess_not_counted', (SELECT count(*) FROM bill WHERE any_cess),
      'party_state_not_compared', (SELECT count(*) FROM bill
                                    WHERE v_state = '' AND pstate <> '' AND src <> 'INVOICE')),
    -- Bills with no rate, but a saved tax amount: in 3.1(a), not by rate.
    'saved_tax_no_rate', (SELECT jsonb_build_object(
              'bills', count(*),
              'taxable', ROUND(COALESCE(sum(taxable_b), 0), 2),
              'tax', ROUND(COALESCE(sum(g), 0), 2),
              'igst', ROUND(COALESCE(sum(igst_b), 0), 2),
              'cgst', ROUND(COALESCE(sum(cgst_b), 0), 2),
              'sgst', ROUND(COALESCE(sum(g - cgst_b - igst_b), 0), 2))
              FROM bill WHERE kind = 'SALE' AND src = 'STORED' AND NOT by_lines AND g > 0),
    -- Not in any figure above: counted so the screen can say so.
    'unknown', jsonb_build_object(
      'rate_not_recorded', (SELECT jsonb_build_object('bills', COALESCE(sum(n) FILTER (WHERE kind = 'SALE'), 0),
                                                      'returns', COALESCE(sum(n) FILTER (WHERE kind = 'RETURN'), 0),
                                                      'value', ROUND(COALESCE(sum(value) FILTER (WHERE kind = 'SALE'), 0)
                                                                     - COALESCE(sum(value) FILTER (WHERE kind = 'RETURN'), 0), 2))
                              FROM cnt WHERE src = 'UNKNOWN_RATE'),
      'no_lines_no_tax', (SELECT jsonb_build_object('bills', COALESCE(sum(n) FILTER (WHERE kind = 'SALE'), 0),
                                                    'returns', COALESCE(sum(n) FILTER (WHERE kind = 'RETURN'), 0),
                                                    'value', ROUND(COALESCE(sum(value) FILTER (WHERE kind = 'SALE'), 0)
                                                                   - COALESCE(sum(value) FILTER (WHERE kind = 'RETURN'), 0), 2))
                            FROM cnt WHERE src = 'UNKNOWN_NO_LINES'),
      'gst_above_bill', (SELECT jsonb_build_object('bills', COALESCE(sum(n) FILTER (WHERE kind = 'SALE'), 0),
                                                   'returns', COALESCE(sum(n) FILTER (WHERE kind = 'RETURN'), 0),
                                                   'value', ROUND(COALESCE(sum(value) FILTER (WHERE kind = 'SALE'), 0)
                                                                  - COALESCE(sum(value) FILTER (WHERE kind = 'RETURN'), 0), 2))
                           FROM cnt WHERE src = 'UNKNOWN_GST_ABOVE_BILL')),
    -- A shop set to charge no GST: its bills, net of returns, outside 3.1.
    'no_gst_shop', (SELECT jsonb_build_object('bills', COALESCE(sum(n) FILTER (WHERE kind = 'SALE'), 0),
                                              'returns', COALESCE(sum(n) FILTER (WHERE kind = 'RETURN'), 0),
                                              'value', ROUND(COALESCE(sum(value) FILTER (WHERE kind = 'SALE'), 0)
                                                             - COALESCE(sum(value) FILTER (WHERE kind = 'RETURN'), 0), 2))
                      FROM cnt WHERE src = 'NO_GST_SHOP'))
    INTO v_out;
  RETURN v_out;
END
$fn$;

-- ---------------------------------------------------------------------------
-- GSTR-1 from the same rows: every counted bill with its rate split, the
-- returns (credit notes) as one figure, and an HSN table that spreads each
-- bill's rate rows over its lines of that rate by line value (the paisa left
-- by rounding goes to the largest line). Unknown bills are not in any section;
-- the GSTR-3B answer for the period rides along, so the screen shows the same
-- counts and the tie-out compares like with like.
CREATE OR REPLACE FUNCTION public.get_gstr1_outward(p_tenant_id uuid, p_from date, p_to date)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $fn$
DECLARE
  v_3b  jsonb;
  v_out jsonb;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_from > p_to THEN
    RAISE EXCEPTION 'GSTR1_PERIOD_INVALID: the period must start on or before its end (got % to %)', p_from, p_to
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_3b := public.get_gstr3b_outward(p_tenant_id, p_from, p_to);

  WITH r AS MATERIALIZED (
    SELECT * FROM public.gst_outward_rows(p_tenant_id, p_from, p_to)
  ), bills AS (
    SELECT * FROM r WHERE r.rec = 'BILL' AND r.kind = 'SALE' AND r.src IN ('INVOICE', 'STORED', 'LINES')
  ), rets AS (
    SELECT * FROM r WHERE r.rec = 'BILL' AND r.kind = 'RETURN' AND r.src IN ('INVOICE', 'STORED', 'LINES')
  ), rws AS (
    SELECT * FROM r WHERE r.rec = 'ROW' AND r.kind = 'SALE'
  ), ln AS (
    -- The counted bills' stored lines by HSN and unit, for Table 12 only.
    SELECT si.sale_id AS doc_id, si.tax_rate AS rate,
           COALESCE(NULLIF(btrim(si.hsn_code), ''), '---') AS hsn,
           upper(COALESCE(NULLIF(btrim(si.unit), ''), 'NOS')) AS uqc,
           sum(COALESCE(si.quantity, 0)) AS qty, sum(COALESCE(si.line_total, 0)) AS lt,
           (array_agg(si.product_name ORDER BY si.line_no))[1] AS description
      FROM public.sale_items si
      JOIN bills b ON b.doc_id = si.sale_id
     WHERE si.tenant_id = p_tenant_id AND si.deleted_at IS NULL
     GROUP BY si.sale_id, si.tax_rate, 3, 4
  ), hk AS (
    SELECT w.doc_id, w.rate, w.taxable AS x_taxable, w.igst AS x_igst, w.cgst AS x_cgst, w.sgst AS x_sgst,
           l.hsn, l.uqc, l.qty, l.lt, l.description,
           sum(l.lt) OVER (PARTITION BY w.doc_id, w.rate) AS tot,
           row_number() OVER (PARTITION BY w.doc_id, w.rate ORDER BY l.lt DESC, l.hsn, l.uqc) AS k
      FROM rws w
      JOIN ln l ON l.doc_id = w.doc_id AND l.rate = w.rate
     WHERE w.rate IS NOT NULL
  ), hp AS (
    SELECT hk.*,
           CASE WHEN k > 1 THEN CASE WHEN tot = 0 THEN 0 ELSE ROUND(x_taxable * lt / tot, 2) END END AS p_taxable,
           CASE WHEN k > 1 THEN CASE WHEN tot = 0 THEN 0 ELSE ROUND(x_igst * lt / tot, 2) END END AS p_igst,
           CASE WHEN k > 1 THEN CASE WHEN tot = 0 THEN 0 ELSE ROUND(x_cgst * lt / tot, 2) END END AS p_cgst,
           CASE WHEN k > 1 THEN CASE WHEN tot = 0 THEN 0 ELSE ROUND(x_sgst * lt / tot, 2) END END AS p_sgst
      FROM hk
  ), hs AS (
    SELECT hp.doc_id, hp.rate, hp.hsn, hp.uqc, hp.qty, hp.description,
           CASE WHEN k > 1 THEN p_taxable ELSE x_taxable - COALESCE(sum(p_taxable) OVER w, 0) END AS taxable,
           CASE WHEN k > 1 THEN p_igst ELSE x_igst - COALESCE(sum(p_igst) OVER w, 0) END AS igst,
           CASE WHEN k > 1 THEN p_cgst ELSE x_cgst - COALESCE(sum(p_cgst) OVER w, 0) END AS cgst,
           CASE WHEN k > 1 THEN p_sgst ELSE x_sgst - COALESCE(sum(p_sgst) OVER w, 0) END AS sgst
      FROM hp
    WINDOW w AS (PARTITION BY hp.doc_id, hp.rate)
    UNION ALL
    -- A bill whose GST has no rate split: one row, HSN and rate not known.
    SELECT w.doc_id, NULL::numeric, '---', 'NOS',
           COALESCE((SELECT sum(l.qty) FROM ln l WHERE l.doc_id = w.doc_id), 0), NULL::text,
           w.taxable, w.igst, w.cgst, w.sgst
      FROM rws w
     WHERE w.rate IS NULL
  )
  SELECT jsonb_build_object(
    'period_from', p_from,
    'period_to', p_to,
    'tax_mode', v_3b->'tax_mode',
    'bills', COALESCE((SELECT jsonb_agg(jsonb_build_object(
              'id', b.doc_id, 'invoice_no', b.invoice_no, 'date', b.doc_date,
              'party_name', b.party_name, 'gstin', CASE WHEN b.b2b THEN b.party_gstin END,
              'b2b', b.b2b, 'inter', b.inter, 'place_of_supply', b.pstate_label, 'source', b.src,
              'value', ROUND(b.total, 2), 'taxable', ROUND(b.taxable_b, 2), 'tax', ROUND(b.g, 2),
              'igst', ROUND(b.igst_b, 2), 'cgst', ROUND(b.cgst_b, 2), 'sgst', ROUND(b.g - b.cgst_b - b.igst_b, 2),
              'rates', (SELECT jsonb_agg(jsonb_build_object(
                          'rate', trim_scale(w.rate), 'taxable', ROUND(w.taxable, 2),
                          'igst', ROUND(w.igst, 2), 'cgst', ROUND(w.cgst, 2), 'sgst', ROUND(w.sgst, 2))
                          ORDER BY w.rate NULLS LAST)
                          FROM rws w WHERE w.doc_id = b.doc_id))
              ORDER BY b.doc_date, b.invoice_no) FROM bills b), '[]'::jsonb),
    'totals', (SELECT jsonb_build_object(
              'bills', count(*),
              'value', ROUND(COALESCE(sum(total), 0), 2),
              'taxable', ROUND(COALESCE(sum(taxable_b), 0), 2),
              'igst', ROUND(COALESCE(sum(igst_b), 0), 2),
              'cgst', ROUND(COALESCE(sum(cgst_b), 0), 2),
              'sgst', ROUND(COALESCE(sum(g - cgst_b - igst_b), 0), 2),
              'tax', ROUND(COALESCE(sum(g), 0), 2))
              FROM bills),
    -- Returns (credit notes) in the period. GSTR-3B 3.1 nets them; this
    -- screen has no credit-note section yet, so they are one figure.
    'returns', (SELECT jsonb_build_object(
              'count', count(*),
              'value', ROUND(COALESCE(sum(total), 0), 2),
              'taxable', ROUND(COALESCE(sum(taxable_b), 0), 2),
              'igst', ROUND(COALESCE(sum(igst_b), 0), 2),
              'cgst', ROUND(COALESCE(sum(cgst_b), 0), 2),
              'sgst', ROUND(COALESCE(sum(g - cgst_b - igst_b), 0), 2),
              'tax', ROUND(COALESCE(sum(g), 0), 2))
              FROM rets),
    'hsn', COALESCE((SELECT jsonb_agg(jsonb_build_object(
              'hsn', q.hsn, 'description', q.description, 'uqc', q.uqc, 'rate', q.rate, 'qty', q.qty,
              'taxable', q.taxable, 'igst', q.igst, 'cgst', q.cgst, 'sgst', q.sgst)
              ORDER BY q.hsn, q.rate NULLS LAST, q.uqc)
              FROM (SELECT hsn, uqc, trim_scale(rate) AS rate, min(description) AS description,
                           trim_scale(sum(qty)) AS qty,
                           ROUND(sum(taxable), 2) AS taxable, ROUND(sum(igst), 2) AS igst,
                           ROUND(sum(cgst), 2) AS cgst, ROUND(sum(sgst), 2) AS sgst
                      FROM hs GROUP BY hsn, uqc, trim_scale(rate)) q), '[]'::jsonb),
    'gstr3b', v_3b)
    INTO v_out;
  RETURN v_out;
END
$fn$;

-- ---------------------------------------------------------------------------
-- GSTR-3B section 4: input tax as each purchase line saved it.
CREATE OR REPLACE FUNCTION public.get_gstr3b_inward(p_tenant_id uuid, p_from date, p_to date)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $fn$
DECLARE
  v_tz   text;
  v_home text;
  v_reg  text;
  v_mode text;
  v_shop text;
  v_out  jsonb;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_from > p_to THEN
    RAISE EXCEPTION 'GSTR3B_PERIOD_INVALID: the period must start on or before its end (got % to %)', p_from, p_to
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  SELECT s.tz, CASE WHEN left(s.gst_no, 2) ~ '^[0-9]{2}$' THEN left(s.gst_no, 2) ELSE '' END
    INTO v_tz, v_home FROM public.gst_shop_settings(p_tenant_id) s;
  -- The shop's registration as purchase_line_tax_verdict decides it when a
  -- line is saved; used only for a line saved before itc_eligible existed.
  SELECT upper(COALESCE(to_jsonb(bp) ->> 'gst_registration_type', '')),
         upper(COALESCE(bp.tax_mode, '')), btrim(COALESCE(bp.gst_no, ''))
    INTO v_reg, v_mode, v_shop
    FROM public.business_profile bp WHERE bp.tenant_id = p_tenant_id
   ORDER BY bp.updated_at DESC NULLS LAST LIMIT 1;
  IF COALESCE(v_reg, '') NOT IN ('REGULAR', 'COMPOSITION', 'UNREGISTERED') THEN
    v_reg := CASE WHEN COALESCE(v_mode, '') = 'NONE' OR COALESCE(v_shop, '') = '' THEN 'UNREGISTERED' ELSE 'REGULAR' END;
  END IF;

  WITH rt0 AS (
    SELECT r.id, r.purchase_id, COALESCE(r.total_amount, 0) AS value
      FROM public.purchase_returns r
     WHERE r.tenant_id = p_tenant_id AND r.deleted_at IS NULL AND r.date BETWEEN p_from AND p_to
  ), ln AS (
    -- Lines in the period (by the shop's own day), and the lines those returns return.
    SELECT p.id, COALESCE(p.bill_id, p.id) AS bill_key, NULLIF(btrim(p.bill_no), '') IS NULL AS no_bill_no,
           COALESCE(p.total_amount, 0) AS gross, p.tax_rate, p.taxable_amount,
           p.cgst_amount, p.sgst_amount, p.igst_amount, p.itc_eligible,
           upper(regexp_replace(COALESCE(NULLIF(btrim(p.supplier_gstin), ''), NULLIF(btrim(s.gstin), ''), ''), '\s', '', 'g')) AS gstin,
           CASE
             WHEN p.date ~ '^\d{4}-\d{2}-\d{2}$' THEN p.date::date
             WHEN p.date ~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?\s*(Z|z|[+-]\d{2}(:?\d{2})?)$'
               THEN (p.date::timestamptz AT TIME ZONE v_tz)::date
             WHEN p.date ~ '^\d{4}-\d{2}-\d{2}[T ]' THEN left(p.date, 10)::date
           END AS day
      FROM public.purchases p
      LEFT JOIN public.suppliers s ON s.id = p.supplier_id AND s.tenant_id = p.tenant_id
     WHERE p.tenant_id = p_tenant_id AND p.deleted_at IS NULL
       AND (left(p.date, 10) BETWEEN to_char(p_from - 1, 'YYYY-MM-DD') AND to_char(p_to + 1, 'YYYY-MM-DD')
            OR p.id IN (SELECT rt0.purchase_id FROM rt0))
  ), lt AS (
    SELECT ln.*,
           ln.gstin ~ '^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z][0-9A-Z]Z[0-9A-Z]$' AS valid_gstin,
           CASE WHEN ln.cgst_amount IS NOT NULL OR ln.sgst_amount IS NOT NULL OR ln.igst_amount IS NOT NULL THEN 'SAVED'
                WHEN ln.tax_rate IS NOT NULL THEN 'RATE'
                ELSE 'NOT_RECORDED' END AS src,
           CASE WHEN ln.tax_rate IS NOT NULL THEN
                  CASE WHEN ln.taxable_amount IS NOT NULL THEN ROUND(ln.taxable_amount * ln.tax_rate / 100, 2)
                       ELSE ROUND(ln.gross - ln.gross / (1 + ln.tax_rate / 100.0), 2) END
           END AS rate_tax
      FROM ln
  ), la AS (
    SELECT lt.*,
           COALESCE(lt.itc_eligible, v_reg = 'REGULAR' AND lt.valid_gstin) AS eligible,
           CASE lt.src WHEN 'SAVED' THEN COALESCE(lt.igst_amount, 0)
                       WHEN 'RATE' THEN CASE WHEN x.inter THEN lt.rate_tax ELSE 0 END ELSE 0 END AS igst,
           CASE lt.src WHEN 'SAVED' THEN COALESCE(lt.cgst_amount, 0)
                       WHEN 'RATE' THEN CASE WHEN x.inter THEN 0 ELSE ROUND(lt.rate_tax / 2, 2) END ELSE 0 END AS cgst,
           CASE lt.src WHEN 'SAVED' THEN COALESCE(lt.sgst_amount, 0)
                       WHEN 'RATE' THEN CASE WHEN x.inter THEN 0 ELSE lt.rate_tax - ROUND(lt.rate_tax / 2, 2) END ELSE 0 END AS sgst
      FROM lt
      CROSS JOIN LATERAL (SELECT lt.valid_gstin AND v_home <> '' AND left(lt.gstin, 2) <> v_home AS inter) x
  ), lp AS (
    SELECT la.*, la.igst + la.cgst + la.sgst AS tax,
           CASE WHEN la.src = 'NOT_RECORDED' THEN NULL
                ELSE COALESCE(la.taxable_amount, la.gross - (la.igst + la.cgst + la.sgst)) END AS taxable
      FROM la WHERE la.day BETWEEN p_from AND p_to
  ), rt AS (
    -- A return reverses its line's tax in the share of the line's value it returns.
    SELECT rt0.id, rt0.value, la.eligible,
           CASE WHEN la.id IS NOT NULL AND la.src <> 'NOT_RECORDED' AND la.gross > 0
                THEN LEAST(rt0.value / la.gross, 1) END AS ratio,
           la.igst, la.cgst, la.sgst
      FROM rt0 LEFT JOIN la ON la.id = rt0.purchase_id
  ), rn AS (
    SELECT rt.*, ROUND(rt.igst * rt.ratio, 2) AS r_igst, ROUND(rt.cgst * rt.ratio, 2) AS r_cgst,
           ROUND(rt.sgst * rt.ratio, 2) AS r_sgst
      FROM rt WHERE rt.ratio IS NOT NULL
  ), e AS (
    SELECT COALESCE(sum(igst) FILTER (WHERE eligible), 0) AS ig, COALESCE(sum(cgst) FILTER (WHERE eligible), 0) AS cg,
           COALESCE(sum(sgst) FILTER (WHERE eligible), 0) AS sg,
           COALESCE(sum(igst) FILTER (WHERE NOT eligible), 0) AS nig, COALESCE(sum(cgst) FILTER (WHERE NOT eligible), 0) AS ncg,
           COALESCE(sum(sgst) FILTER (WHERE NOT eligible), 0) AS nsg
      FROM lp WHERE src <> 'NOT_RECORDED'
  ), er AS (
    SELECT COALESCE(sum(r_igst) FILTER (WHERE eligible), 0) AS ig, COALESCE(sum(r_cgst) FILTER (WHERE eligible), 0) AS cg,
           COALESCE(sum(r_sgst) FILTER (WHERE eligible), 0) AS sg,
           COALESCE(sum(r_igst) FILTER (WHERE NOT eligible), 0) AS nig, COALESCE(sum(r_cgst) FILTER (WHERE NOT eligible), 0) AS ncg,
           COALESCE(sum(r_sgst) FILTER (WHERE NOT eligible), 0) AS nsg
      FROM rn
  )
  SELECT jsonb_build_object(
    'period_from', p_from,
    'period_to', p_to,
    'registration', v_reg,
    -- 4(A)(5): credit the lines saved, less what returns in the period reverse.
    'itc', jsonb_build_object('igst', ROUND(e.ig - er.ig, 2), 'cgst', ROUND(e.cg - er.cg, 2),
                              'sgst', ROUND(e.sg - er.sg, 2), 'cess', 0),
    'itc_before_returns', jsonb_build_object('igst', ROUND(e.ig, 2), 'cgst', ROUND(e.cg, 2), 'sgst', ROUND(e.sg, 2)),
    -- Tax the lines saved with no credit: supplier without a valid GSTIN, or
    -- the shop not on regular GST (the line's saved verdict).
    'ineligible', jsonb_build_object('igst', ROUND(e.nig - er.nig, 2), 'cgst', ROUND(e.ncg - er.ncg, 2),
                                     'sgst', ROUND(e.nsg - er.nsg, 2)),
    'purchases', (SELECT jsonb_build_object('bills', count(DISTINCT bill_key), 'lines', count(*),
                                            'value', ROUND(COALESCE(sum(gross), 0), 2)) FROM lp),
    'recorded', (SELECT jsonb_build_object('bills', count(DISTINCT bill_key), 'lines', count(*),
                                           'value', ROUND(COALESCE(sum(gross), 0), 2),
                                           'taxable', ROUND(COALESCE(sum(taxable), 0), 2),
                                           'igst', ROUND(COALESCE(sum(igst), 0), 2),
                                           'cgst', ROUND(COALESCE(sum(cgst), 0), 2),
                                           'sgst', ROUND(COALESCE(sum(sgst), 0), 2),
                                           'tax', ROUND(COALESCE(sum(tax), 0), 2))
                   FROM lp WHERE src <> 'NOT_RECORDED'),
    'from_rate', (SELECT jsonb_build_object('lines', count(*), 'tax', ROUND(COALESCE(sum(tax), 0), 2))
                    FROM lp WHERE src = 'RATE'),
    -- No GST saved on the line: no tax, never a guessed rate.
    'not_recorded', (SELECT jsonb_build_object('bills', count(DISTINCT bill_key), 'lines', count(*),
                                               'value', ROUND(COALESCE(sum(gross), 0), 2))
                       FROM lp WHERE src = 'NOT_RECORDED'),
    'no_gstin', (SELECT jsonb_build_object('bills', count(DISTINCT bill_key), 'lines', count(*),
                                           'tax', ROUND(COALESCE(sum(tax), 0), 2))
                   FROM lp WHERE src <> 'NOT_RECORDED' AND NOT valid_gstin),
    -- Credit taken on lines with no supplier bill number: GSTR-2B cannot match them.
    'no_bill_no', (SELECT jsonb_build_object('bills', count(DISTINCT bill_key), 'lines', count(*),
                                             'tax', ROUND(COALESCE(sum(tax), 0), 2))
                     FROM lp WHERE src <> 'NOT_RECORDED' AND eligible AND no_bill_no),
    'returns', jsonb_build_object(
      'count', (SELECT count(*) FROM rt),
      'value', (SELECT ROUND(COALESCE(sum(value), 0), 2) FROM rt),
      'netted', (SELECT count(*) FROM rn),
      'igst', ROUND(er.ig, 2), 'cgst', ROUND(er.cg, 2), 'sgst', ROUND(er.sg, 2),
      'not_netted', (SELECT count(*) FROM rt WHERE ratio IS NULL),
      'not_netted_value', (SELECT ROUND(COALESCE(sum(value), 0), 2) FROM rt WHERE ratio IS NULL)))
    INTO v_out
    FROM e CROSS JOIN er;
  RETURN v_out;
END
$fn$;

-- ---------------------------------------------------------------------------
-- Ask AI: GST on purchases, from get_gstr3b_inward. Same signature, same
-- owner check (ai_owner_tenant); the 18% and assumed_rate are gone.
CREATE OR REPLACE FUNCTION public.ai_gst_input(p_from date, p_to date)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = public
AS $fn$
DECLARE
  v_tenant uuid := public.ai_owner_tenant();
  j        jsonb;
BEGIN
  j := public.get_gstr3b_inward(v_tenant, p_from, p_to);
  RETURN jsonb_build_object(
    'period_from', p_from, 'period_to', p_to, 'as_of', now(),
    'bill_count', (j #>> '{purchases,bills}')::int,
    'invoice_value', (j #>> '{purchases,value}')::numeric,
    -- Only lines that saved GST: their value, taxable value and tax.
    'recorded_bills', (j #>> '{recorded,bills}')::int,
    'recorded_value', (j #>> '{recorded,value}')::numeric,
    'taxable_value', (j #>> '{recorded,taxable}')::numeric,
    'cgst', (j #>> '{recorded,cgst}')::numeric,
    'sgst', (j #>> '{recorded,sgst}')::numeric,
    'igst', (j #>> '{recorded,igst}')::numeric,
    'input_gst', (j #>> '{recorded,tax}')::numeric,
    'not_recorded_bills', (j #>> '{not_recorded,bills}')::int,
    'not_recorded_value', (j #>> '{not_recorded,value}')::numeric,
    'no_gstin_bills', (j #>> '{no_gstin,bills}')::int,
    'no_gstin_gst', (j #>> '{no_gstin,tax}')::numeric,
    'no_bill_no_bills', (j #>> '{no_bill_no,bills}')::int,
    'no_bill_no_gst', (j #>> '{no_bill_no,tax}')::numeric,
    'not_claimable_gst', ROUND((j #>> '{ineligible,igst}')::numeric + (j #>> '{ineligible,cgst}')::numeric
                               + (j #>> '{ineligible,sgst}')::numeric, 2),
    'returns_gst', ROUND((j #>> '{returns,igst}')::numeric + (j #>> '{returns,cgst}')::numeric
                         + (j #>> '{returns,sgst}')::numeric, 2),
    -- What GSTR-3B section 4 shows for the same dates.
    'gstr3b_itc', ROUND((j #>> '{itc,igst}')::numeric + (j #>> '{itc,cgst}')::numeric
                        + (j #>> '{itc,sgst}')::numeric, 2));
END
$fn$;

-- ---------------------------------------------------------------------------
-- Ask AI: the gap between the books' GST on sales and the GSTR-3B screen.
-- books_gst is unchanged (sale_gst_amount, as get_pl_ranged posts it);
-- screen_gst is now what the screen shows: get_gstr3b_outward's 3.1(a).
CREATE OR REPLACE FUNCTION public.ai_gst_screen_check(p_from date, p_to date)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path = public
AS $fn$
DECLARE
  v_tenant uuid := public.ai_owner_tenant();
  v_mode   text;
  v_books_gst numeric;  v_count int;
  j jsonb;
BEGIN
  SELECT COALESCE(bp.tax_mode, 'EXCLUSIVE') INTO v_mode
    FROM public.business_profile bp WHERE bp.tenant_id = v_tenant AND bp.deleted_at IS NULL LIMIT 1;

  WITH s AS (
    SELECT s.id, s."totalAmount" AS total
      FROM public.sales s
     WHERE s.tenant_id = v_tenant AND s.deleted_at IS NULL
       AND public.ai_countable(s.voided_at, s.status, s."paymentStatus")
       AND s.date::date BETWEEN p_from AND p_to
  )
  SELECT (SELECT COALESCE(SUM(public.sale_gst_amount(s.id, COALESCE(v_mode, 'EXCLUSIVE'), s.total)), 0) FROM s),
         (SELECT COUNT(*) FROM s)
    INTO v_books_gst, v_count;

  j := public.get_gstr3b_outward(v_tenant, p_from, p_to);

  RETURN jsonb_build_object(
    'period_from', p_from, 'period_to', p_to, 'as_of', now(),
    'screen_gst', ROUND((j #>> '{section3_1,a,igst}')::numeric + (j #>> '{section3_1,a,cgst}')::numeric
                        + (j #>> '{section3_1,a,sgst}')::numeric, 2),
    'books_gst', ROUND(v_books_gst, 2),
    'screen_taxable', ROUND((j #>> '{section3_1,a,taxable}')::numeric + (j #>> '{section3_1,c,taxable}')::numeric, 2),
    -- The screen's taxable value is each bill less its GST: no round-off gap.
    'bill_rounding', 0,
    'bill_count', v_count,
    -- Why the screen can differ from the books: returns netted, bills left
    -- out because their GST cannot be worked out, saved tax read as saved.
    'screen_returns', (j #>> '{counts,returns_counted}')::int,
    'screen_left_out', COALESCE((j #>> '{unknown,rate_not_recorded,bills}')::int, 0)
                       + COALESCE((j #>> '{unknown,no_lines_no_tax,bills}')::int, 0)
                       + COALESCE((j #>> '{unknown,gst_above_bill,bills}')::int, 0),
    'screen_stored_differs', (j #>> '{counts,stored_differs_from_lines}')::int);
END
$fn$;

COMMENT ON FUNCTION public.gst_outward_rows(uuid, date, date) IS
  'Internal: get_gstr3b_outward''s per-bill GST rule as rows. Read only by get_gstr3b_outward and get_gstr1_outward.';
COMMENT ON FUNCTION public.get_gstr3b_outward(uuid, date, date) IS
  'GSTR-3B outward figures for a period from what each bill charged (formal invoice, saved bill tax, '
  'else sale_gst_amount), net of returns. Read by web and phone; do not work outward GST out anywhere else.';
COMMENT ON FUNCTION public.get_gstr1_outward(uuid, date, date) IS
  'GSTR-1 per bill from gst_outward_rows (the GSTR-3B rule): bills with their rate split, returns, HSN. '
  'Read by web and phone.';
COMMENT ON FUNCTION public.get_gstr3b_inward(uuid, date, date) IS
  'GSTR-3B section 4 from the tax each purchase line saved; nothing saved is counted, never assumed. '
  'Read by web, phone and ai_gst_input.';

REVOKE ALL ON FUNCTION public.gst_shop_settings(uuid) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.gst_outward_rows(uuid, date, date) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.get_gstr3b_outward(uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_gstr3b_outward(uuid, date, date) TO authenticated;
REVOKE ALL ON FUNCTION public.get_gstr1_outward(uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_gstr1_outward(uuid, date, date) TO authenticated;
REVOKE ALL ON FUNCTION public.get_gstr3b_inward(uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_gstr3b_inward(uuid, date, date) TO authenticated;
-- The two Ask AI functions keep their grants (authenticated); PUBLIC and anon closed.
REVOKE ALL ON FUNCTION public.ai_gst_input(date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ai_gst_input(date, date) TO authenticated;
REVOKE ALL ON FUNCTION public.ai_gst_screen_check(date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ai_gst_screen_check(date, date) TO authenticated;

DO $post$
DECLARE
  r record;
  p record;
  bad text := '';
BEGIN
  FOR r IN SELECT * FROM (VALUES
    -- (signature, body md5, security definer, volatility, callers)
    ('gst_shop_settings(uuid)',                  '5ab9d675c0bb748a7ede95d8d44a4999', false, 'none'),
    ('gst_outward_rows(uuid,date,date)',         '1323637728da0af4eacf6eff94580351',     false, 'none'),
    ('get_gstr3b_outward(uuid,date,date)',       '559eb30414de921b5fab7ba3094866cd',   true,  'signed_in'),
    ('get_gstr1_outward(uuid,date,date)',        '45c870d4f383102f71b2f6c1b8887417',    true,  'signed_in'),
    ('get_gstr3b_inward(uuid,date,date)',        'ae71a82abe68923d7ab664e35a448142',    true,  'signed_in'),
    ('ai_gst_input(date,date)',                  'ceddeadd1e907b739eaa41b2078fb37c',    false, 'signed_in'),
    ('ai_gst_screen_check(date,date)',           'b314f1fd315e1a73690c8e0faeaaa401', false, 'signed_in')
  ) AS t(sig, src_md5, definer, callers) LOOP
    SELECT * INTO p FROM pg_proc WHERE oid = to_regprocedure('public.' || r.sig);
    IF NOT FOUND THEN RAISE EXCEPTION '% was not created', r.sig; END IF;
    IF md5(p.prosrc) <> r.src_md5 THEN
      bad := bad || format('%s md5 %s; ', r.sig, md5(p.prosrc));
    END IF;
    IF p.prosecdef <> r.definer OR p.provolatile <> 's' OR p.proconfig IS DISTINCT FROM ARRAY['search_path=public'] THEN
      RAISE EXCEPTION '% must be STABLE, search_path=public, security definer = %', r.sig, r.definer;
    END IF;
    IF r.definer AND strpos(p.prosrc, 'IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN') = 0 THEN
      RAISE EXCEPTION '% lost its shop check', r.sig;
    END IF;
    IF has_function_privilege('anon', p.oid, 'EXECUTE')
       OR EXISTS (SELECT 1 FROM aclexplode(p.proacl) a WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE')
       OR (r.callers = 'signed_in') <> has_function_privilege('authenticated', p.oid, 'EXECUTE') THEN
      RAISE EXCEPTION '% grants are wrong (callers: %)', r.sig, r.callers;
    END IF;
    IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = p.proname) <> 1 THEN
      RAISE EXCEPTION '% must have exactly one signature', p.proname;
    END IF;
  END LOOP;
  IF bad <> '' THEN
    RAISE EXCEPTION 'bodies are not the ones this file was written with: %', bad;
  END IF;
END
$post$;
