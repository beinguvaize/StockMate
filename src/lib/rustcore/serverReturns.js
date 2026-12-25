/**
 * Tests only: the returns serverReturns.test.js puts through the core, and the
 * SQL that asks the SERVER's own functions about them. See serverBills.js for
 * how the answers are recorded (RUST_RETURNS_SQL instead of RUST_CORE_SQL).
 * It reads no shop: the functions run as copies of their live bodies over
 * temporary tables.
 */
import { rng, genBill, genStage2, pick, int, RATES, MODES } from './genBills';

const EACH = 800;

/** A bill with ids, now and then the same product twice, and part of it back. */
function withReturn(r, { cart, taxMode, discount }, { whole = false, exactRate = false, step = 1000 } = {}) {
  const items = cart.map((c, i) => ({
    id: i > 0 && r() < 0.15 ? 'p0' : `p${i}`, quantity: c.quantity, rate: c.price, taxRate: c.taxRate,
  }));
  const chosen = whole ? items : items.filter(() => r() < 0.6);
  const lines = (chosen.length ? chosen : items.slice(0, 1)).map((it) => {
    const n = Math.round(it.quantity * step);
    const loose = n % step !== 0;
    const back = whole ? n : loose ? int(r, 1, n) : int(r, 1, n / step) * step;
    // The return form sends the bill's rate rounded to the paisa.
    return { id: it.id, quantity: back / step, rate: exactRate ? it.rate : Math.round(it.rate * 100) / 100, taxRate: it.taxRate };
  });
  const gst = taxMode !== 'NONE';
  return {
    sale: { items, discount: parseFloat(discount) || 0, gst_after_discount: gst && r() < 0.9 },
    lines, taxMode, balance: pick(r, [null, 0, int(r, -500000, 500000)]),
  };
}

function typed(r) {
  const cart = Array.from({ length: int(r, 1, 6) }, () => ({ price: int(r, 100, 99999) / 100, quantity: int(r, 1, 12), taxRate: pick(r, RATES) }));
  return { cart, taxMode: pick(r, MODES), discount: pick(r, ['', '', String(int(r, 1, 50))]) };
}

/** A quantity with 4 to 6 decimals, as an import or another program can write it. */
function fine(r) {
  const b = typed(r);
  return { ...b, cart: b.cart.map((c) => ({ ...c, quantity: int(r, 1, 9999999) / pick(r, [1e4, 1e5, 1e6]) })) };
}

/**
 * One product on two or three lines at different GST rates and prices (one may be
 * free, or have a price below a paisa that the form rounds), often an earlier
 * return on the bill, and the bill's own total and money: the rules of
 * 20270253, and the closing of 20270295. `first` is the earlier return; `held` what the refund is held to.
 */
function twoRates(r, least = 2) {
  const taxMode = pick(r, MODES);
  const step = r() < 0.7 ? 1 : 1000;
  const items = [];
  for (let p = 0, n = int(r, 1, 3); p < n; p += 1) {
    const rate = r() < 0.15 ? int(r, 1000, 999999) / 1000 : int(r, 100, 99999) / 100;
    const at = p === 0 || r() < 0.3 ? int(r, least, 3) : 1;
    for (let k = 0; k < at; k += 1) {
      items.push({ id: `p${p}`, quantity: int(r, 1, 6 * step) / step, rate: r() < 0.7 ? rate : pick(r, [0, int(r, 100, 99999) / 100]), taxRate: taxMode === 'NONE' ? 0 : pick(r, RATES) });
    }
  }
  // Not sort() with r(): each Node version calls that a different number of times.
  for (let i = items.length - 1; i > 0; i -= 1) { const j = int(r, 0, i); [items[i], items[j]] = [items[j], items[i]]; }
  const sub = items.reduce((a, i) => a + i.quantity * i.rate, 0);
  const discount = r() < 0.5 ? Math.min(int(r, 1, 20000) / 100, Math.round(sub * 100) / 100) : 0;
  const cut = sub > 0 ? 1 - discount / sub : 0;
  const exact = items.reduce((a, i) => a + i.quantity * i.rate * cut * (taxMode === 'EXCLUSIVE' ? 1 + i.taxRate / 100 : 1), 0);
  const total = Math.round(exact * pick(r, [1, 1, 1, 1, 0.9]) * 100) / 100;
  const part = (chance) => items.filter(() => r() < chance).map((it) => ({
    id: it.id, quantity: r() < 0.6 ? it.quantity : int(r, 1, Math.round(it.quantity * step)) / step, rate: Math.round(it.rate * 100) / 100,
    taxRate: r() < 0.8 ? it.taxRate : pick(r, RATES), // an old app names no rate, or another one
  }));
  const one = { id: items[0].id, quantity: items[0].quantity, rate: Math.round(items[0].rate * 100) / 100, taxRate: items[0].taxRate };
  const walkIn = r() < 0.5;
  const status = pick(r, ['PAID', 'PAID', 'PARTIAL', 'UNPAID']);
  const lines = part(0.6);
  return {
    sale: { items, discount, gst_after_discount: r() < 0.85 },
    first: r() < 0.6 ? part(0.4) : [], lines: lines.length ? lines : [one], taxMode,
    balance: walkIn ? null : pick(r, [0, int(r, -500000, 500000)]),
    held: { total, status, paid: status === 'PAID' ? total : status === 'UNPAID' ? 0 : Math.round(total * r() * 100) / 100 },
  };
}

export function serverReturns() {
  const set = (kind, seed, gen) => {
    const r = rng(seed);
    return Array.from({ length: EACH }, () => ({ kind, ...gen(r) }));
  };
  return [
    ...set('any', 888001, (r) => withReturn(r, genBill(r))),
    ...set('packet', 888002, (r) => withReturn(r, genStage2(r), { exactRate: true })),
    ...set('typed', 888003, (r) => withReturn(r, typed(r))),
    ...set('whole', 888004, (r) => withReturn(r, typed(r), { whole: true })),
    ...set('whole-any', 888005, (r) => withReturn(r, genBill(r), { whole: true, exactRate: true })),
    ...set('fine', 888006, (r) => withReturn(r, fine(r), { whole: r() < 0.3, step: 1e6 })),
    ...set('two-rates', 888007, twoRates),
    ...set('held', 888008, (r) => twoRates(r, 1)),
  ];
}

export function serverReturnsSql(cases) {
  const input = JSON.stringify(cases.map((c) => [
    c.taxMode, c.sale.discount, c.sale.gst_after_discount,
    c.sale.items.map((i) => ({ id: i.id, quantity: i.quantity, rate: i.rate, taxRate: i.taxRate })),
    c.lines.map((l) => ({ id: l.id, name: 'x', quantity: l.quantity, rate: l.rate, taxRate: l.taxRate })),
    c.balance == null ? null : c.balance / 100,
    (c.first || []).map((l) => ({ id: l.id, name: 'x', quantity: l.quantity, rate: l.rate, taxRate: l.taxRate })),
    c.held ? [c.held.total, c.held.status, c.held.paid] : null,
  ]));
  return `CREATE TEMP TABLE c_in AS
SELECT o::int AS id, e->>0 AS m, (e->>1)::numeric AS d, (e->>2)::boolean AS f, e->3 AS bill, e->4 AS back, (e->>5)::numeric AS bal, e->6 AS first,
       NULLIF(e->7, 'null'::jsonb) AS held,
       ('00000000-0000-0000-0000-00000000000' || CASE e->>0 WHEN 'NONE' THEN '1' WHEN 'INCLUSIVE' THEN '2' ELSE '3' END)::uuid AS t
  FROM jsonb_array_elements($j$${input}$j$::jsonb) WITH ORDINALITY x(e, o);
CREATE TEMP TABLE bp_t AS SELECT DISTINCT t AS tenant_id, m AS tax_mode FROM c_in;
CREATE TEMP TABLE s_t AS SELECT id::text AS id, t AS tenant_id, d AS discount, f AS gst_after_discount,
       (held->>0)::numeric AS "totalAmount", held->>1 AS "paymentStatus", (held->>2)::numeric AS "paidAmount",
       m AS gst_mode, bill AS items, NULL::text AS delivery_method FROM c_in;
CREATE TEMP TABLE t_t AS SELECT tenant_id AS id, 'RETAIL'::text AS business_type FROM bp_t;
CREATE TEMP TABLE sr_t (id text, tenant_id uuid, sale_id text, total_amount numeric, deleted_at timestamptz);
CREATE TEMP TABLE cr_t (return_id text, tenant_id uuid, amount numeric, deleted_at timestamptz);
CREATE INDEX ON sr_t (sale_id);
CREATE TEMP TABLE p_t AS SELECT 'p' || g AS id, t.tenant_id, 0::numeric AS "costPrice" FROM generate_series(0, 60) g, bp_t t;
CREATE TEMP TABLE sbc_t (sale_id text, product_id text, unit_cost numeric, created_at timestamptz, deleted_at timestamptz);
CREATE TEMP TABLE si_t AS
SELECT c.id::text AS sale_id, c.t AS tenant_id, k::int AS line_no, z->>'id' AS product_id, (z->>'quantity')::numeric AS quantity,
       (z->>'rate')::numeric AS rate, (z->>'quantity')::numeric * (z->>'rate')::numeric AS line_total, (z->>'taxRate')::numeric AS tax_rate, NULL::timestamptz AS deleted_at
  FROM c_in c, jsonb_array_elements(c.bill) WITH ORDINALITY y(z, k);
CREATE TEMP TABLE ri_t (tenant_id uuid, return_id text, line_no int, product_id text, product_name text, hsn_code text, quantity numeric,
  rate numeric, tax_rate numeric, cess_rate numeric, cost_price numeric, discount_share numeric,
  line_total numeric GENERATED ALWAYS AS (quantity * rate) STORED, deleted_at timestamptz);
CREATE INDEX ON s_t (id);
CREATE INDEX ON si_t (sale_id);
CREATE INDEX ON ri_t (return_id);
ANALYZE s_t;
ANALYZE si_t;
CREATE FUNCTION pg_temp._client_balance(uuid, c text) RETURNS numeric LANGUAGE sql AS 'SELECT bal FROM pg_temp.c_in WHERE id = c::int';
DO $x$
DECLARE
  sig text;
  f text;
  n text;
  names text[] := ARRAY['sale_gst_way', 'sales_return_figures', 'sale_units_back', 'sales_return_line_terms', 'sales_return_refund_capped', 'sale_order_discount_shares', 'write_sales_return_lines', 'sales_return_refund_total', 'sales_return_gst_amount', 'client_refund_limit'];
BEGIN
  FOREACH sig IN ARRAY ARRAY['public.sale_order_discount_shares(text)', 'public.sale_units_back(uuid,text,text,text,jsonb)', 'public.sales_return_line_terms(text,uuid,text,jsonb)',
    'public.write_sales_return_lines(text,uuid,text,jsonb)', 'public.sale_gst_way(text,uuid)', 'public.sales_return_figures(text,uuid,text,numeric)',
    'public.sales_return_refund_total(text,uuid,text,numeric)', 'public.sales_return_gst_amount(text,uuid,text,numeric)',
    'public.sales_return_refund_capped(text,uuid,text,text,numeric)', 'public.client_refund_limit(uuid,text,numeric)'] LOOP
    f := pg_get_functiondef(sig::regprocedure);
    FOREACH n IN ARRAY names || ARRAY['_client_balance'] LOOP f := replace(f, 'public.' || n, 'pg_temp.' || n); END LOOP;
    f := replace(f, 'public.is_global_admin()', 'true');
    f := replace(f, 'public.sales_return_items', 'pg_temp.ri_t');
    f := replace(f, 'public.sales_returns', 'pg_temp.sr_t');
    f := replace(f, 'public.client_refunds', 'pg_temp.cr_t');
    f := replace(f, 'public.sale_items', 'pg_temp.si_t');
    f := replace(f, 'public.sale_batch_consumption', 'pg_temp.sbc_t');
    f := replace(f, 'public.business_profile', 'pg_temp.bp_t');
    f := replace(f, 'public.products', 'pg_temp.p_t');
    f := replace(f, 'public.tenants', 'pg_temp.t_t');
    f := replace(f, 'public.sales', 'pg_temp.s_t');
    IF f ~ 'public\\.(?!current_tenant_id)' THEN RAISE EXCEPTION 'still reads a real table or function: %', sig; END IF;
    EXECUTE f;
  END LOOP;
END $x$;
DO $x$
DECLARE c record;
BEGIN
  FOR c IN SELECT * FROM c_in ORDER BY id LOOP
    PERFORM pg_temp.write_sales_return_lines(c.id::text, c.t, c.id::text, c.back);
  END LOOP;
  IF (SELECT count(*) FROM ri_t) <> (SELECT sum(jsonb_array_length(back)) FROM c_in) THEN RAISE EXCEPTION 'a return line was not written'; END IF;
END $x$;
ANALYZE ri_t;
-- The held cases: the earlier return, then this one, as process_sales_return
-- does it: write the lines, then the capped refund. 'X': refused, not written.
CREATE TEMP TABLE h_t (id int, rid text, got text);
CREATE FUNCTION pg_temp.one_return(c pg_temp.c_in, rid text, items jsonb) RETURNS text LANGUAGE plpgsql AS $f$
DECLARE v numeric; cust text := CASE WHEN c.bal IS NOT NULL THEN c.id::text END;
BEGIN
  IF jsonb_array_length(items) = 0 THEN RETURN ''; END IF;
  PERFORM pg_temp.write_sales_return_lines(rid, c.t, c.id::text, items);
  v := pg_temp.sales_return_refund_capped(rid, c.t, c.id::text, cust,
         (SELECT ROUND(sum((z->>'quantity')::numeric * (z->>'rate')::numeric), 2) FROM jsonb_array_elements(items) z));
  INSERT INTO pg_temp.sr_t VALUES (rid, c.t, c.id::text, v, NULL);
  IF cust IS NULL THEN INSERT INTO pg_temp.cr_t VALUES (rid, c.t, v, NULL); END IF;
  RETURN concat_ws(',', round(v * 100)::bigint, round(pg_temp.sales_return_gst_amount(rid, c.t, c.m, v) * 100)::bigint,
    round(pg_temp.client_refund_limit(c.t, cust, v) * 100)::bigint,
    (SELECT string_agg(round(COALESCE(discount_share, 0) * 100)::bigint::text, ',' ORDER BY line_no) FROM pg_temp.ri_t WHERE return_id = rid));
EXCEPTION WHEN check_violation THEN RETURN 'X';
END $f$;
DO $x$
DECLARE c pg_temp.c_in; e text;
BEGIN
  DELETE FROM ri_t WHERE return_id IN (SELECT id::text FROM c_in WHERE held IS NOT NULL);
  FOR c IN SELECT * FROM c_in WHERE held IS NOT NULL ORDER BY id LOOP
    e := pg_temp.one_return(c, c.id || 'e', c.first);
    INSERT INTO h_t VALUES (c.id, c.id::text, e || '/' || pg_temp.one_return(c, c.id::text, c.back));
  END LOOP;
END $x$;
CREATE TEMP TABLE a_t AS
SELECT c.id, c.m, c.t, c.bal, pg_temp.sales_return_refund_total(c.id::text, c.t, c.id::text,
         (SELECT ROUND(sum((z->>'quantity')::numeric * (z->>'rate')::numeric), 2) FROM jsonb_array_elements(c.back) z)) AS total
  FROM c_in c WHERE c.held IS NULL;
SELECT jsonb_build_object(
  'functions', (SELECT jsonb_object_agg(proname, md5(prosrc)) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
                 AND proname IN ('sale_gst_way', 'sales_return_figures', 'sale_units_back', 'sales_return_line_terms', 'sales_return_refund_capped', 'sale_order_discount_shares', 'write_sales_return_lines', 'sales_return_refund_total', 'sales_return_gst_amount', 'client_refund_limit')),
  'refund', (SELECT string_agg(concat_ws(',', round(total * 100)::bigint,
                 round(pg_temp.sales_return_gst_amount(id::text, t, m, total) * 100)::bigint,
                 round(pg_temp.client_refund_limit(t, CASE WHEN bal IS NOT NULL THEN id::text END, total) * 100)::bigint), ';' ORDER BY id) FROM a_t),
  'shares', (SELECT string_agg((SELECT string_agg(round(COALESCE(discount_share, 0) * 100)::bigint::text, ',' ORDER BY line_no) FROM ri_t WHERE return_id = a_t.id::text), ';' ORDER BY id) FROM a_t),
  'held', (SELECT string_agg(got, ';' ORDER BY id) FROM h_t)
) AS answers;
`;
}
