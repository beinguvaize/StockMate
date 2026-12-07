-- GSTR-3B outward tax from what each bill charged, in one place
-- ============================================================================
--
-- The web GSTR-3B worked outward GST out again in the browser from
-- sales.items, line by line, with its own rounding; the phone read only
-- invoices rows, which almost no sale has, and showed 0.00. Neither agreed
-- with the books: gl_post_sales posts output GST from sale_gst_amount.
--
-- get_gstr3b_outward(shop, from, to) returns the outward side of GSTR-3B for
-- a period, read by web and phone. New function only: nothing existing
-- changes, no overload is created, no sale is written.
--
-- WHERE A BILL'S GST COMES FROM, in this order:
--   INVOICE   a formal GST invoice for the sale (not the INV-<sale> row that
--             process_sale writes for a credit bill) that saved CGST/SGST/IGST:
--             those amounts, as saved.
--   STORED    sales.tax, the bill's own saved tax (between 0 and the total).
--   LINES     no saved amount: sale_gst_amount, the rule the ledger posts,
--             from each line's saved rate and the shop's tax mode. Counted as
--             derived so the screen can say so.
--   A bill is NOT counted, and is returned as unknown with a count, when it
--   has no lines and no saved tax, when a line saved no rate (it is never read
--   as 18%), or when sale_gst_amount set its GST to 0 because the line GST
--   was below 0 or above the bill.
--   A shop whose tax mode is NONE charges no GST: its bills are returned as
--   their own figure, outside 3.1.
--
-- RULES
--   * Voided, cancelled and deleted sales are left out (the ledger's set).
--   * Returns (sales_returns, the app's credit notes) dated in the period
--     are netted off, as GSTR-3B nets credit notes: their GST is
--     sales_return_gst_amount, the rule the ledger posts.
--   * Taxable value = bill total - its GST, so taxable + tax adds up to the
--     bills to the paisa. CGST = ROUND(GST / 2, 2) per bill, SGST the rest.
--   * IGST when the party's state and the shop's state are both known and
--     differ: the same test the billing engine charges by.
--   * Lines at 0% go to 3.1(c) (nil rated / exempt), never 3.1(a).
--   * by_rate splits each bill over its line rates; the paisa left by rounding
--     and the bill's round-off go to its main rate, so the rows add up to 3.1.
--   * 3.2: inter-state bills to parties with no valid GSTIN, by state.
--     Composition and UIN holders cannot be told apart from stored data.
--   * Cess: sale_gst_amount carries none. Bills with a cess rate on a line are
--     counted, never guessed.
--
-- Read-only, STABLE, SECURITY DEFINER with the strict shop check, for
-- signed-in callers only. It mirrors sale_gst_amount's line expression to
-- spread a bill over its rates, so it refuses to install against any other
-- body of sale_gst_amount or sales_return_gst_amount.

DO $pre$
DECLARE
  r record;
BEGIN
  FOR r IN SELECT * FROM (VALUES
    -- (signature, md5(prosrc) on production, 6 Dec 2026)
    ('sale_gst_amount(text,text,numeric)', '3b37d2a18847b07c9407cacc6954cde0'),
    ('sales_return_gst_amount(text,uuid,text,numeric)', '46ad7a812ff657661ccd7cf77368a1ad'),
    ('current_tenant_id()', '34bfde680ebbf1e57e3012958da3cb7b'),
    ('is_global_admin()', 'c515c03a8dc4a1c4f9a8f95b2df9db6a')
  ) AS t(sig, src_md5) LOOP
    IF to_regprocedure('public.' || r.sig) IS NULL
       OR (SELECT md5(prosrc) FROM pg_proc WHERE oid = to_regprocedure('public.' || r.sig)) <> r.src_md5 THEN
      RAISE EXCEPTION '% is missing or not the body this was written against; re-read it before applying', r.sig;
    END IF;
  END LOOP;
  IF EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'get_gstr3b_outward'
              AND oid IS DISTINCT FROM to_regprocedure('public.get_gstr3b_outward(uuid,date,date)')) THEN
    RAISE EXCEPTION 'another get_gstr3b_outward signature exists; drop it first';
  END IF;
END
$pre$;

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
  v_tz    text;
  v_out   jsonb;
BEGIN
  IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN
    RAISE EXCEPTION 'Access denied';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_from > p_to THEN
    RAISE EXCEPTION 'GSTR3B_PERIOD_INVALID: the period must start on or before its end (got % to %)', p_from, p_to
      USING ERRCODE = 'invalid_parameter_value';
  END IF;

  -- The tax mode as the ledger reads it (gl_post_sales), the shop's state and
  -- its time zone (a stored instant is counted on the shop's own day).
  SELECT COALESCE(bp.tax_mode, 'EXCLUSIVE'), lower(btrim(COALESCE(bp.state, ''))), btrim(COALESCE(bp.timezone, ''))
    INTO v_mode, v_state, v_tz
    FROM public.business_profile bp
   WHERE bp.tenant_id = p_tenant_id
   ORDER BY bp.deleted_at NULLS FIRST
   LIMIT 1;
  v_mode := COALESCE(v_mode, 'EXCLUSIVE');
  v_state := COALESCE(v_state, '');
  IF v_tz IS NULL OR NOT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name = v_tz) THEN
    v_tz := 'Asia/Kolkata';
  END IF;

  WITH docs AS (
    SELECT 'SALE'::text AS kind, s.id, 1 AS sgn, COALESCE(s."totalAmount", 0) AS total,
           s.tax AS stored_tax, s.items, s."shopId" AS client_id, s."customerInfo" AS ci
      FROM public.sales s
     WHERE s.tenant_id = p_tenant_id
       AND s.deleted_at IS NULL
       AND s.voided_at IS NULL
       -- The ledger's exclusion set (gl_post_sales, get_pl_ranged).
       AND upper(COALESCE(s.status, ''))          NOT IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
       AND upper(COALESCE(s."paymentStatus", '')) NOT IN ('VOIDED','VOID','CANCELLED','FAILED','REFUNDED')
       AND left(s.date, 10) BETWEEN to_char(p_from - 1, 'YYYY-MM-DD') AND to_char(p_to + 1, 'YYYY-MM-DD')
       AND (CASE
              WHEN s.date ~ '^\d{4}-\d{2}-\d{2}$' THEN s.date::date
              WHEN s.date ~ '^\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)?\s*(Z|z|[+-]\d{2}(:?\d{2})?)$'
                THEN (s.date::timestamptz AT TIME ZONE v_tz)::date
              WHEN s.date ~ '^\d{4}-\d{2}-\d{2}[T ]' THEN left(s.date, 10)::date
            END) BETWEEN p_from AND p_to
    UNION ALL
    SELECT 'RETURN', r.id, -1, COALESCE(r.total_amount, 0),
           NULL::numeric, r.items, COALESCE(os."shopId", r.client_id), os."customerInfo"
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
           fi.id IS NOT NULL AS has_fi,
           COALESCE(fi.cgst_amount, 0) AS fi_cgst, COALESCE(fi.sgst_amount, 0) AS fi_sgst,
           COALESCE(fi.igst_amount, 0) AS fi_igst, fi.taxable_amount AS fi_taxable,
           COALESCE(fi.is_interstate, false) AS fi_inter
      FROM docs d
      LEFT JOIN public.clients c ON c.id = d.client_id AND c.tenant_id = p_tenant_id
      LEFT JOIN LATERAL (
        SELECT i.id, i.cgst_amount, i.sgst_amount, i.igst_amount, i.taxable_amount, i.is_interstate, i.place_of_supply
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

COMMENT ON FUNCTION public.get_gstr3b_outward(uuid, date, date) IS
  'GSTR-3B outward figures for a period from what each bill charged (formal invoice, saved bill tax, '
  'else sale_gst_amount), net of returns. Read by web and phone; do not work outward GST out anywhere else.';

REVOKE ALL ON FUNCTION public.get_gstr3b_outward(uuid, date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_gstr3b_outward(uuid, date, date) TO authenticated;

DO $post$
DECLARE
  v_oid oid := to_regprocedure('public.get_gstr3b_outward(uuid,date,date)');
  p record;
BEGIN
  IF v_oid IS NULL THEN RAISE EXCEPTION 'get_gstr3b_outward was not created'; END IF;
  SELECT * INTO p FROM pg_proc WHERE oid = v_oid;
  IF md5(p.prosrc) <> 'ce487d50cbb8c3458e5257ee812e606a' THEN
    RAISE EXCEPTION 'get_gstr3b_outward body is not the one this file was written with (md5 %)', md5(p.prosrc);
  END IF;
  IF NOT p.prosecdef OR p.provolatile <> 's' OR p.proconfig IS DISTINCT FROM ARRAY['search_path=public'] THEN
    RAISE EXCEPTION 'get_gstr3b_outward must be SECURITY DEFINER, STABLE, search_path=public';
  END IF;
  IF strpos(p.prosrc, 'IF NOT COALESCE(p_tenant_id = public.current_tenant_id(), false) AND NOT public.is_global_admin() THEN') = 0 THEN
    RAISE EXCEPTION 'get_gstr3b_outward lost its shop check';
  END IF;
  IF NOT has_function_privilege('authenticated', v_oid, 'EXECUTE')
     OR has_function_privilege('anon', v_oid, 'EXECUTE')
     OR EXISTS (SELECT 1 FROM aclexplode(p.proacl) a WHERE a.grantee = 0 AND a.privilege_type = 'EXECUTE') THEN
    RAISE EXCEPTION 'get_gstr3b_outward grants are wrong: signed-in only';
  END IF;
  IF (SELECT count(*) FROM pg_proc WHERE pronamespace = 'public'::regnamespace AND proname = 'get_gstr3b_outward') <> 1 THEN
    RAISE EXCEPTION 'get_gstr3b_outward must have exactly one signature';
  END IF;
END
$post$;
