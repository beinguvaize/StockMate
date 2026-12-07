-- Demo Kirana Store re-seed, step 3 of 4: three months of trading through the
-- real write paths.                                             PREPARED, NOT RUN.
--
-- Run after 02. One MCP execute_sql call per chunk: paste this whole file and
-- add ONE line at the end, for example
--     SELECT * FROM pg_temp.demo_run('2026-09-05', '2026-09-20');
-- Chunks, in this order (each is its own transaction; ~45-90 s of work in all):
--     2026-09-05..2026-09-20   2026-09-21..2026-10-04   2026-10-05..2026-10-18
--     2026-10-19..2026-11-01   2026-11-02..2026-11-15   2026-11-16..2026-11-29
--     2026-11-30..2026-12-06
-- A chunk that fails rolls back whole; fix and run the same chunk again. A
-- chunk that already ran is a no-op the second time (every write has a fixed
-- id and is skipped when that id exists).
-- (The first chunk starts on 5 Sep: the first purchases land two days before
-- the first bills.) Later "top up the demo to today": change the window end
-- '2026-12-06' in demo_bill_plan/demo_purchase_plan to today and run
-- demo_run(<day after last run>, <today>); the plan is a pure function of the
-- date, so earlier days plan exactly as before.
--
-- Write paths used (the same RPCs the apps call; nothing is inserted into a
-- money table directly):
--   process_purchase        stock in, FIFO batch, cost price, supplier balance,
--                           purchase GL + cash book, with bill_no, supplier
--                           GSTIN and the CGST/SGST or IGST split
--   settle_supplier_payment pays credit purchase bills ~3 weeks later
--   process_sale            bill + sale_items lines + stock out + FIFO COGS +
--                           cash book + GL + automatic invoice for credit
--   process_sales_return    a few returns, stock back, credit note
--   settle_client_payment   collections on the 10th and 25th
-- Plain inserts only for master data the app also writes plainly: two new
-- inter-state B2B customers and one inter-state supplier.
--
-- The plan (all deterministic, from md5 of fixed keys):
--   ~6-9 bills a day (more at weekends), 1-5 lines, 24 kirana products at
--   0/5/12/18/28% GST (shop is EXCLUSIVE: total = lines + GST);
--   ~55% cash, ~28% UPI, ~10% credit, ~7% part-paid credit;
--   two inter-state B2B bills (Tamil Nadu, Karnataka; IGST on GSTR-1), both
--   paid in full on the day -- a credit B2B bill would carry an automatic
--   invoice row with no tax split, which GSTR-1 would then read as 0 tax;
--   ~1 in 80 cash/UPI bills gets a one-item return 3 days later;
--   purchases every 14 days per supplier (dairy every 7, the Chennai supplier
--   every 28) sized to the next cycle's sales + 20%, ~40% on credit.
--
-- People signed in to the demo while this runs: their screens refresh with
-- the new bills on the next sync. Do not run while a marketing video is
-- being recorded.

CREATE OR REPLACE FUNCTION pg_temp.rnd(k text) RETURNS float8
LANGUAGE sql IMMUTABLE AS $$
  SELECT ('x' || substr(md5(k), 1, 8))::bit(32)::bigint / 4294967296.0
$$;

-- Fixed catalogue for the plan: price, cost (as on 6 Dec 2026), GST rate and
-- supplier. Fixed here so a re-run plans the same quantities and money even
-- after purchases have moved costPrice.
CREATE OR REPLACE FUNCTION pg_temp.demo_catalogue()
RETURNS TABLE (pid text, sp numeric, cp numeric, rate numeric, sup text)
LANGUAGE sql IMMUTABLE AS $$
  SELECT * FROM (VALUES
    ('DM-P-01', 270, 240,  5, 'DM-S-01'), ('DM-P-02', 135, 110,  5, 'DM-S-01'),
    ('DM-P-03',  48,  40,  5, 'DM-S-01'), ('DM-P-04',1320,1150,  5, 'DM-S-01'),
    ('DM-P-05', 155, 130,  5, 'DM-S-01'), ('DM-P-06',  62,  52, 12, 'DM-S-04'),
    ('DM-P-07',  30,  27,  0, 'DM-S-04'), ('DM-P-08',  35,  28,  5, 'DM-S-04'),
    ('DM-P-09',  14,  11, 18, 'DM-S-02'), ('DM-P-10',  85,  70, 18, 'DM-S-02'),
    ('DM-P-11',  45,  38,  5, 'DM-S-02'), ('DM-P-12',  28,  22,  5, 'DM-S-01'),
    ('DM-P-13', 260, 220,  5, 'DM-S-07'), ('DM-P-14', 175, 145, 18, 'DM-S-07'),
    ('DM-P-15', 110,  88, 18, 'DM-S-05'), ('DM-P-16',  36,  28, 18, 'DM-S-05'),
    ('DM-P-17', 145, 115, 18, 'DM-S-05'), ('DM-P-18',  24,  18, 18, 'DM-S-05'),
    ('DM-P-19',  40,  30, 18, 'DM-S-02'), ('DM-P-20',  58,  45, 12, 'DM-S-02'),
    ('DM-P-21',  40,  30, 28, 'DM-S-06'), ('DM-P-22',  20,  13, 18, 'DM-S-06'),
    ('DM-P-23',  45,  35, 18, 'DM-S-05'), ('DM-P-24', 180, 150,  0, 'DM-S-04')
  ) AS v(pid, sp, cp, rate, sup)
$$;

-- Every bill in the window, with its lines as the POS sends them.
CREATE OR REPLACE FUNCTION pg_temp.demo_bill_plan()
RETURNS TABLE (bill_id text, d date, client text, method text, paid numeric,
               items jsonb, total numeric)
LANGUAGE sql STABLE AS $$
  WITH t AS (SELECT '3d666d92-f5b4-44c3-a811-270557ad2fc6'::uuid AS t),
  cat AS (
    SELECT c.*, p.name, p.hsn_code, p.unit, row_number() OVER (ORDER BY c.pid) AS rn
      FROM pg_temp.demo_catalogue() c
      JOIN public.products p ON p.id = c.pid AND p.tenant_id = (SELECT t FROM t)
  ),
  days AS (SELECT g::date AS d FROM generate_series('2026-09-07'::date, '2026-12-06'::date, '1 day') g),
  bills AS (
    SELECT d, 'DM7-S-' || to_char(d, 'YYMMDD') || '-' || lpad(k::text, 2, '0') AS bill_id
      FROM days,
      LATERAL generate_series(1, 6 + floor(pg_temp.rnd('n' || d) * 3)::int
                                 + CASE WHEN extract(isodow FROM d) IN (6, 7) THEN 2 ELSE 0 END) k
  ),
  picks AS (
    SELECT b.bill_id, j,
           1 + floor(pg_temp.rnd(b.bill_id || 'p' || j) * (SELECT count(*) FROM cat))::int AS rn
      FROM bills b,
      LATERAL generate_series(1, 1 + floor(power(pg_temp.rnd(b.bill_id || 'm'), 1.6) * 5)::int) j
  ),
  lines AS (
    SELECT DISTINCT ON (p.bill_id, c.pid) p.bill_id, p.j, c.*,
           CASE WHEN c.pid IN ('DM-P-01', 'DM-P-04') THEN 1
                ELSE 1 + floor(pg_temp.rnd(p.bill_id || 'q' || c.pid) * 3)::int END AS qty
      FROM picks p JOIN cat c USING (rn)
     ORDER BY p.bill_id, c.pid, p.j
  ),
  retail AS (
    SELECT bill_id, d,
           jsonb_agg(jsonb_build_object('id', pid, 'name', name, 'quantity', qty,
                     'rate', sp, 'price', sp, 'taxRate', rate, 'hsn', hsn_code,
                     'unit', unit, 'cess', 0) ORDER BY j) AS items,
           round(sum(qty * sp * (1 + rate / 100.0)), 2) AS total
      FROM lines JOIN bills USING (bill_id)
     GROUP BY bill_id, d
  ),
  paid_how AS (
    SELECT r.*, pg_temp.rnd(r.bill_id || 'pay') AS u,
           'DM-C-' || lpad((1 + floor(pg_temp.rnd(r.bill_id || 'c') * 15))::int::text, 2, '0') AS who
      FROM retail r
  )
  SELECT bill_id, d,
         CASE WHEN u >= 0.83 OR pg_temp.rnd(bill_id || 'named') < 0.2 THEN who END,
         CASE WHEN u < 0.55 THEN 'CASH' WHEN u < 0.83 THEN 'UPI' ELSE 'CREDIT' END,
         CASE WHEN u < 0.83 THEN NULL
              WHEN u < 0.93 THEN 0
              ELSE round(total * 0.4) END,
         items, total
    FROM paid_how
  UNION ALL
  -- The two inter-state B2B bills, paid in full on the day.
  SELECT x.bill_id, x.d, x.client, x.method, NULL::numeric,
         jsonb_agg(jsonb_build_object('id', c.pid, 'name', c.name, 'quantity', x.q,
                   'rate', c.sp, 'price', c.sp, 'taxRate', c.rate, 'hsn', c.hsn_code,
                   'unit', c.unit, 'cess', 0) ORDER BY c.pid),
         round(sum(x.q * c.sp * (1 + c.rate / 100.0)), 2)
    FROM (VALUES
      ('DM7-B2B-261015', '2026-10-15'::date, 'DM-C-16', 'UPI',  'DM-P-04', 4),
      ('DM7-B2B-261015', '2026-10-15'::date, 'DM-C-16', 'UPI',  'DM-P-01', 10),
      ('DM7-B2B-261015', '2026-10-15'::date, 'DM-C-16', 'UPI',  'DM-P-05', 12),
      ('DM7-B2B-261120', '2026-11-20'::date, 'DM-C-17', 'BANK', 'DM-P-17', 12),
      ('DM7-B2B-261120', '2026-11-20'::date, 'DM-C-17', 'BANK', 'DM-P-15', 24),
      ('DM7-B2B-261120', '2026-11-20'::date, 'DM-C-17', 'BANK', 'DM-P-21', 24)
    ) AS x(bill_id, d, client, method, pid, q)
    JOIN cat c ON c.pid = x.pid
   GROUP BY x.bill_id, x.d, x.client, x.method
$$;

-- Purchase lines: per supplier cycle, the next cycle's planned sales + 20%.
CREATE OR REPLACE FUNCTION pg_temp.demo_purchase_plan()
RETURNS TABLE (purchase_id text, bill_no text, d date, sup text, pid text,
               qty numeric, taxable numeric, rate numeric, cgst numeric,
               sgst numeric, igst numeric, total numeric, pay text)
LANGUAGE sql STABLE AS $$
  WITH sups AS (
    SELECT * FROM (VALUES
      ('DM-S-01', 'MWD', 14, false), ('DM-S-02', 'KFA', 14, false),
      ('DM-S-04', 'DFD',  7, false), ('DM-S-05', 'CHC', 14, false),
      ('DM-S-06', 'BVH', 14, false), ('DM-S-07', 'CST', 28, true)
    ) AS s(sup, prefix, cycle, interstate)
  ),
  cycles AS (
    SELECT s.*, g::date AS d
      FROM sups s,
      LATERAL generate_series('2026-09-05'::date, '2026-12-06'::date,
                              make_interval(days => s.cycle)) g
  ),
  demand AS (
    SELECT b.d, e->>'id' AS pid, (e->>'quantity')::numeric AS q
      FROM pg_temp.demo_bill_plan() b, jsonb_array_elements(b.items) e
  ),
  need AS (
    SELECT c.*, k.pid, k.cp, k.rate,
           ceil(1.2 * COALESCE((SELECT sum(q) FROM demand dm
                                 WHERE dm.pid = k.pid
                                   AND dm.d >= c.d AND dm.d < c.d + c.cycle), 0)) AS qty
      FROM cycles c JOIN pg_temp.demo_catalogue() k ON k.sup = c.sup
  ),
  money AS (
    SELECT n.*, round(n.qty * n.cp, 2) AS taxable,
           round(round(n.qty * n.cp, 2) * n.rate / 100.0, 2) AS tax
      FROM need n WHERE n.qty > 0
  )
  SELECT 'DM7-P-' || to_char(d, 'YYMMDD') || '-' || substr(pid, 6),
         prefix || '/' || to_char(d, 'YYMMDD'),
         d, sup, pid, qty, taxable, rate,
         CASE WHEN interstate THEN 0 ELSE round(tax / 2, 2) END,
         CASE WHEN interstate THEN 0 ELSE tax - round(tax / 2, 2) END,
         CASE WHEN interstate THEN tax ELSE 0 END,
         taxable + tax,
         CASE WHEN pg_temp.rnd(sup || to_char(d, 'YYMMDD') || 'pay') < 0.4 THEN 'CREDIT' ELSE 'CASH' END
    FROM money
$$;

CREATE OR REPLACE FUNCTION pg_temp.demo_run(p_from date, p_to date)
RETURNS TABLE (kind text, written int, skipped int)
LANGUAGE plpgsql AS $$
DECLARE
  t   constant uuid := '3d666d92-f5b4-44c3-a811-270557ad2fc6';
  u   constant uuid := 'aca5c6ab-b582-4e26-9ed8-e0d05786e2e5';
  v_day date;
  r   record;
  n_p int := 0; s_p int := 0; n_sp int := 0;
  n_s int := 0; s_s int := 0; n_r int := 0; n_c int := 0;
  v_owed numeric;
  v_gst  text;
BEGIN
  IF (SELECT tn.name FROM public.tenants tn WHERE tn.id = t) IS DISTINCT FROM 'Demo Kirana Store' THEN
    RAISE EXCEPTION 'Tenant % is not Demo Kirana Store; stopping', t;
  END IF;
  IF (SELECT us.tenant_id FROM public.users us WHERE us.id = u::text) IS DISTINCT FROM t THEN
    RAISE EXCEPTION 'Demo user is not in the demo shop; stopping';
  END IF;
  IF public.is_restoring() THEN RAISE EXCEPTION 'restore running; stopping'; END IF;
  IF EXISTS (SELECT 1 FROM public.sales WHERE tenant_id = t AND id ~ '^DM-S[2-5]-' AND deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Run 02_retire_seeded_bills.sql first';
  END IF;
  IF p_from < '2026-09-05' OR p_to < p_from THEN
    RAISE EXCEPTION 'Bad window % .. %', p_from, p_to;
  END IF;

  -- Act as the demo shop's owner for this transaction only: the RPCs check
  -- the caller's shop (current_tenant_id() reads auth.uid()). No role claim,
  -- so permission checks meant for app users treat this like the owner.
  PERFORM set_config('request.jwt.claims', json_build_object('sub', u)::text, true);

  -- Master data (idempotent).
  INSERT INTO public.clients (id, tenant_id, name, state, gstin, gst_no, client_type, price_tier, credit_days, billing_address)
  VALUES ('DM-C-16', t, 'Chennai Fresh Mart', 'TAMIL NADU', '33AACCF4321Q1Z5', '33AACCF4321Q1Z5', 'WHOLESALE', 'WHOLESALE', 15, 'Anna Nagar, Chennai'),
         ('DM-C-17', t, 'Bengaluru Daily Needs', 'KARNATAKA', '29AABCD8765R1Z3', '29AABCD8765R1Z3', 'WHOLESALE', 'WHOLESALE', 15, 'Jayanagar, Bengaluru')
  ON CONFLICT (id) DO NOTHING;
  INSERT INTO public.suppliers (id, tenant_id, name, gstin, credit_days)
  VALUES ('DM-S-07', t, 'Chennai Spice & Beverage Traders', '33AAECS7788K1Z9', 21)
  ON CONFLICT (id) DO NOTHING;

  -- The plan, worked out once per run.
  DROP TABLE IF EXISTS pg_temp._bp;
  DROP TABLE IF EXISTS pg_temp._pp;
  CREATE TEMP TABLE _bp ON COMMIT DROP AS SELECT * FROM pg_temp.demo_bill_plan();
  CREATE TEMP TABLE _pp ON COMMIT DROP AS SELECT * FROM pg_temp.demo_purchase_plan();

  FOR v_day IN SELECT g::date FROM generate_series(p_from, p_to, '1 day') g LOOP

    -- 1. Purchases dated today.
    FOR r IN SELECT * FROM _pp pp WHERE pp.d = v_day ORDER BY pp.purchase_id LOOP
      IF EXISTS (SELECT 1 FROM public.purchases WHERE id = r.purchase_id) THEN
        s_p := s_p + 1; CONTINUE;
      END IF;
      SELECT gstin INTO v_gst FROM public.suppliers WHERE id = r.sup AND tenant_id = t;
      PERFORM public.process_purchase(
        p_id => r.purchase_id, p_product_id => r.pid, p_quantity => r.qty,
        p_total_amount => r.total, p_supplier_id => r.sup, p_payment_type => r.pay,
        p_date => to_char(v_day, 'YYYY-MM-DD'), p_notes => 'Bill ' || r.bill_no,
        p_user_id => u::text, p_tenant_id => t, p_bill_no => r.bill_no,
        p_taxable_amount => r.taxable, p_tax_rate => r.rate,
        p_cgst_amount => r.cgst, p_sgst_amount => r.sgst, p_igst_amount => r.igst,
        p_itc_eligible => true, p_supplier_gstin => v_gst, p_place_of_supply => 'KERALA');
      n_p := n_p + 1;
    END LOOP;

    -- 2. Pay credit purchase bills from 21 days ago (one payment per bill).
    FOR r IN SELECT pp.bill_no, pp.sup, sum(pp.total) AS amt
               FROM _pp pp
              WHERE pp.d = v_day - 21 AND pp.pay = 'CREDIT'
              GROUP BY pp.bill_no, pp.sup LOOP
      PERFORM public.settle_supplier_payment(
        p_id => 'DM7-SP-' || replace(r.bill_no, '/', '-'), p_tenant_id => t,
        p_supplier_id => r.sup, p_amount => r.amt, p_method => 'BANK',
        p_date => v_day, p_reference_no => r.bill_no, p_note => 'Paid bill ' || r.bill_no);
      n_sp := n_sp + 1;
    END LOOP;

    -- 3. Bills dated today.
    FOR r IN SELECT * FROM _bp bp WHERE bp.d = v_day ORDER BY bp.bill_id LOOP
      IF EXISTS (SELECT 1 FROM public.sales WHERE id = r.bill_id) THEN
        s_s := s_s + 1; CONTINUE;
      END IF;
      PERFORM public.process_sale(
        p_id => r.bill_id, p_shop_id => r.client, p_items => r.items,
        p_total_amount => r.total, p_payment_method => r.method,
        p_payment_status => CASE WHEN r.method = 'CREDIT' THEN 'UNPAID' ELSE 'PAID' END,
        p_date => to_char(v_day, 'YYYY-MM-DD'), p_user_id => u, p_tenant_id => t,
        p_delivery_method => 'PICKUP', p_source_app => 'WEB', p_paid_amount => r.paid);
      n_s := n_s + 1;
    END LOOP;

    -- 4. Returns: one item back from a few cash/UPI bills of 3 days ago.
    FOR r IN SELECT bp.bill_id, bp.client, bp.items->0 AS it
               FROM _bp bp
              WHERE bp.d = v_day - 3 AND bp.method IN ('CASH', 'UPI') AND bp.bill_id LIKE 'DM7-S-%'
                AND pg_temp.rnd(bp.bill_id || 'ret') < 0.0125 LOOP
      PERFORM public.process_sales_return(
        p_id => 'DM7-R-' || substr(r.bill_id, 7), p_tenant_id => t, p_sale_id => r.bill_id,
        p_invoice_id => NULL, p_client_id => r.client,
        p_client_name => (SELECT name FROM public.clients WHERE id = r.client AND tenant_id = t),
        p_items => jsonb_build_array(jsonb_set(r.it, '{quantity}', '1'::jsonb)),
        p_total_amount => round((r.it->>'rate')::numeric * (1 + (r.it->>'taxRate')::numeric / 100.0), 2),
        p_reason => 'Damaged pack', p_date => v_day);
      n_r := n_r + 1;
    END LOOP;

    -- 5. Collections on the 10th and 25th: 60% of what each customer owes.
    IF extract(day FROM v_day) IN (10, 25) THEN
      FOR r IN SELECT c.id FROM public.clients c
                WHERE c.tenant_id = t AND c.deleted_at IS NULL AND c.id LIKE 'DM-C-%'
                  AND COALESCE(c.outstanding_balance, 0) >= 100
                ORDER BY c.id LOOP
        SELECT outstanding_balance INTO v_owed FROM public.clients WHERE id = r.id AND tenant_id = t;
        PERFORM public.settle_client_payment(
          p_id => 'DM7-CP-' || r.id || '-' || to_char(v_day, 'YYMMDD'), p_tenant_id => t,
          p_client_id => r.id, p_amount => round(v_owed * 0.6), p_date => v_day,
          p_method => CASE WHEN pg_temp.rnd(r.id || v_day) < 0.5 THEN 'CASH' ELSE 'UPI' END,
          p_notes => 'Collection', p_recorded_by => u::text);
        n_c := n_c + 1;
      END LOOP;
    END IF;
  END LOOP;

  RETURN QUERY VALUES ('purchase lines', n_p, s_p), ('supplier payments', n_sp, 0),
                      ('bills', n_s, s_s), ('returns', n_r, 0), ('collections', n_c, 0);
END
$$;
