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
 * A bill whose payment is known, of which some went back before: mostly the rest of it, now and
 * then a part of the rest. `off` is put on what the first return gave back, in paise, so that the
 * rest lands on both sides of the rupee up to which the server settles a rounding.
 */
function last(r) {
  const b = typed(r);
  const { sale, taxMode, balance } = withReturn(r, b, { whole: true });
  const left = sale.items.map((it) => {
    const quantity = r() < 0.3 ? int(r, 1, 9999) / 1000 : it.quantity;
    return { ...it, quantity, first: r() < 0.5 ? int(r, 0, Math.round(quantity * 1000)) : 0 };
  });
  const line = (it, n) => ({ id: it.id, quantity: n / 1000, rate: it.rate, taxRate: it.taxRate });
  const rest = (it) => Math.round(it.quantity * 1000) - it.first;
  const some = r() < 0.15;
  const lines = left.map((it) => line(it, some ? int(r, 0, rest(it)) : rest(it))).filter((l) => l.quantity > 0);
  if (!lines.length) return last(r);
  return {
    sale: { ...sale, items: left.map(({ id, quantity, rate, taxRate }) => ({ id, quantity, rate, taxRate })), gst_after_discount: taxMode !== 'NONE' || r() < 0.2 },
    lines,
    taxMode,
    balance,
    before: left.map((it) => line(it, it.first)).filter((l) => l.quantity > 0),
    off: pick(r, [0, 0, 0, int(r, -150, 150), 100, -100, 101, -101]),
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
    ...set('last', 888007, last),
  ];
}

/** What the form knows of a 'last' bill, as readReturnBill gives it: `[paid, returned]` in paise, by the server. */
export function knownOf(c, [paid, returned]) {
  const back = new Map();
  for (const l of c.before) back.set(l.id, (back.get(l.id) || 0) + l.quantity);
  return { way: c.taxMode, paid: paid / 100, returned: returned / 100, back };
}

export function serverReturnsSql(cases) {
  const named = (lines) => lines.map((l) => ({ id: l.id, name: 'x', quantity: l.quantity, rate: l.rate, taxRate: l.taxRate }));
  const input = JSON.stringify(cases.map((c) => [
    c.taxMode, c.sale.discount, c.sale.gst_after_discount,
    c.sale.items.map((i) => ({ id: i.id, quantity: i.quantity, rate: i.rate, taxRate: i.taxRate })),
    named(c.lines),
    c.balance == null ? null : c.balance / 100,
    c.before ? named(c.before) : null,
    (c.off || 0) / 100,
  ]));
  return `CREATE TEMP TABLE c_in AS
SELECT o::int AS id, e->>0 AS m, (e->>1)::numeric AS d, (e->>2)::boolean AS f, e->3 AS bill, e->4 AS back, (e->>5)::numeric AS bal,
       NULLIF(e->6, 'null'::jsonb) AS before, (e->>7)::numeric AS off,
       ('00000000-0000-0000-0000-00000000000' || CASE e->>0 WHEN 'NONE' THEN '1' WHEN 'INCLUSIVE' THEN '2' ELSE '3' END)::uuid AS t
  FROM jsonb_array_elements($j$${input}$j$::jsonb) WITH ORDINALITY x(e, o);
CREATE TEMP TABLE bp_t AS SELECT DISTINCT t AS tenant_id, m AS tax_mode FROM c_in;
CREATE TEMP TABLE s_t AS SELECT id::text AS id, t AS tenant_id, d AS discount, f AS gst_after_discount,
       CASE WHEN before IS NOT NULL THEN m END AS gst_mode, CASE WHEN before IS NOT NULL THEN 1e9 END AS "totalAmount", bill AS items, 'PICKUP'::text AS delivery_method FROM c_in;
-- for sale_gst_way (20270295): no way kept, so the shop's; and no total, so no return closes the bill or is capped by it.
-- A 'last' bill keeps its way, and its total covers its goods: the server works out what was paid for them.
CREATE TEMP TABLE t_t AS SELECT tenant_id AS id FROM bp_t;
CREATE TEMP TABLE r_t (id text, tenant_id uuid, sale_id text, total_amount numeric, deleted_at timestamptz);
CREATE TEMP TABLE p_t AS SELECT 'p' || g AS id, t.tenant_id, 0::numeric AS "costPrice" FROM generate_series(0, 60) g, bp_t t;
CREATE TEMP TABLE sbc_t (sale_id text, product_id text, unit_cost numeric, created_at timestamptz, deleted_at timestamptz);
CREATE TEMP TABLE si_t AS
SELECT c.id::text AS sale_id, c.t AS tenant_id, k::int AS line_no, z->>'id' AS product_id, (z->>'quantity')::numeric AS quantity,
       (z->>'quantity')::numeric * (z->>'rate')::numeric AS line_total, (z->>'taxRate')::numeric AS tax_rate, NULL::timestamptz AS deleted_at
  FROM c_in c, jsonb_array_elements(c.bill) WITH ORDINALITY y(z, k);
CREATE TEMP TABLE ri_t (tenant_id uuid, return_id text, line_no int, product_id text, product_name text, hsn_code text, quantity numeric,
  rate numeric, tax_rate numeric, cess_rate numeric, cost_price numeric, discount_share numeric,
  line_total numeric GENERATED ALWAYS AS (quantity * rate) STORED, deleted_at timestamptz);
CREATE INDEX ON s_t (id);
CREATE INDEX ON si_t (sale_id);
CREATE INDEX ON ri_t (return_id);
CREATE INDEX ON r_t (sale_id);
ANALYZE s_t;
ANALYZE si_t;
CREATE FUNCTION pg_temp._client_balance(uuid, c text) RETURNS numeric LANGUAGE sql AS 'SELECT bal FROM pg_temp.c_in WHERE id = c::int';
DO $x$
DECLARE
  sig text;
  f text;
  n text;
  names text[] := ARRAY['sale_order_discount_shares', 'sale_gst_way', 'write_sales_return_lines', 'sales_return_figures', 'sales_return_refund_total', 'sales_return_gst_amount', 'client_refund_limit'];
BEGIN
  FOREACH sig IN ARRAY ARRAY['public.sale_order_discount_shares(text)', 'public.sale_gst_way(text,uuid)', 'public.write_sales_return_lines(text,uuid,text,jsonb)',
    'public.sales_return_figures(text,uuid,text,numeric)',
    'public.sales_return_refund_total(text,uuid,text,numeric)', 'public.sales_return_gst_amount(text,uuid,text,numeric)',
    'public.client_refund_limit(uuid,text,numeric)'] LOOP
    CONTINUE WHEN sig ~ 'sale_gst_way|return_figures' AND to_regprocedure(sig) IS NULL;
    f := pg_get_functiondef(sig::regprocedure);
    FOREACH n IN ARRAY names || ARRAY['_client_balance'] LOOP f := replace(f, 'public.' || n, 'pg_temp.' || n); END LOOP;
    f := replace(f, 'public.is_global_admin()', 'true');
    f := replace(f, 'public.sales_return_items', 'pg_temp.ri_t');
    f := replace(f, 'public.sale_items', 'pg_temp.si_t');
    f := replace(f, 'public.sale_batch_consumption', 'pg_temp.sbc_t');
    f := replace(f, 'public.business_profile', 'pg_temp.bp_t');
    f := replace(f, 'public.products', 'pg_temp.p_t');
    f := replace(f, 'public.tenants', 'pg_temp.t_t');
    f := replace(f, 'public.sales_returns', 'pg_temp.r_t');
    f := replace(f, 'public.sales', 'pg_temp.s_t');
    IF f ~ 'public\\.(?!current_tenant_id)' THEN RAISE EXCEPTION 'still reads a real table or function: %', sig; END IF;
    EXECUTE f;
  END LOOP;
END $x$;
DO $x$
DECLARE c record;
BEGIN
  FOR c IN SELECT * FROM c_in ORDER BY id LOOP
    IF jsonb_array_length(c.before) > 0 THEN
      PERFORM pg_temp.write_sales_return_lines('b' || c.id, c.t, c.id::text, c.before);
      INSERT INTO r_t SELECT 'b' || c.id, c.t, c.id::text, GREATEST(c.off + pg_temp.sales_return_refund_total('b' || c.id, c.t, c.id::text, 0), 0);
    END IF;
    PERFORM pg_temp.write_sales_return_lines(c.id::text, c.t, c.id::text, c.back);
  END LOOP;
  IF (SELECT count(*) FROM ri_t) <> (SELECT sum(jsonb_array_length(back) + COALESCE(jsonb_array_length(before), 0)) FROM c_in) THEN RAISE EXCEPTION 'a return line was not written'; END IF;
END $x$;
ANALYZE ri_t;
CREATE TEMP TABLE a_t AS
SELECT c.id, c.m, c.t, c.bal, c.before, pg_temp.sales_return_refund_total(c.id::text, c.t, c.id::text,
         (SELECT ROUND(sum((z->>'quantity')::numeric * (z->>'rate')::numeric), 2) FROM jsonb_array_elements(c.back) z)) AS total
  FROM c_in c;
SELECT jsonb_build_object(
  'functions', (SELECT jsonb_object_agg(proname, md5(prosrc)) FROM pg_proc WHERE pronamespace = 'public'::regnamespace
                 AND proname IN ('sale_order_discount_shares', 'sale_gst_way', 'write_sales_return_lines', 'sales_return_figures', 'sales_return_refund_total', 'sales_return_gst_amount', 'client_refund_limit')),
  'refund', (SELECT string_agg(concat_ws(',', round(total * 100)::bigint,
                 round(pg_temp.sales_return_gst_amount(id::text, t, m, total) * 100)::bigint,
                 round(pg_temp.client_refund_limit(t, CASE WHEN bal IS NOT NULL THEN id::text END, total) * 100)::bigint), ';' ORDER BY id) FROM a_t),
  'known', (SELECT string_agg(concat_ws(',', round(w.paid * 100)::bigint, COALESCE((SELECT round(sum(r.total_amount) * 100)::bigint FROM r_t r WHERE r.sale_id = a_t.id::text), 0)), ';' ORDER BY id)
              FROM a_t, LATERAL pg_temp.sale_gst_way(id::text, t) w WHERE a_t.before IS NOT NULL),
  'shares', (SELECT string_agg((SELECT string_agg(round(COALESCE(discount_share, 0) * 100)::bigint::text, ',' ORDER BY line_no) FROM ri_t WHERE return_id = a_t.id::text), ';' ORDER BY id) FROM a_t)
) AS answers;
`;
}
