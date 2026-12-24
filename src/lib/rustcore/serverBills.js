/**
 * Tests only (never imported by the app): the bills serverAnswers.test.js puts
 * through the core, and the SQL that asks the SERVER's own functions about the
 * same bills. The answers are kept in __fixtures__/serverAnswers.json.
 *
 * To ask again (after a migration changes one of the three functions, or the
 * bills below change), on the DEV project only:
 *   RUST_CORE_SQL=/tmp/server.sql npx vitest run src/lib/rustcore/serverAnswers.test.js
 *   run that file on DEV; it returns one row { answers }, which is the fixture.
 * It reads no shop: till_bill_totals is pure, and the two functions that read a
 * saved bill run as copies of their live bodies over temporary tables.
 */
import { rng, genBill, genStage2, pick, int, RATES, MODES } from './genBills';

const EACH = 1000;
const gcd = (a, b) => (b ? gcd(b, a % b) : a);

/** Whole paise, whole packets: what a cashier types. */
function typed(r) {
  const cart = Array.from({ length: int(r, 1, 6) }, () => ({ price: int(r, 100, 99999) / 100, quantity: int(r, 1, 12), taxRate: pick(r, RATES) }));
  return { cart, taxMode: pick(r, MODES), discount: pick(r, ['', '', String(int(r, 1, 50))]) };
}

/**
 * A GST-included price whose GST is exactly half a paisa: Postgres divides to
 * a limited number of digits, the core keeps the exact fraction.
 */
function halfPaisaGst(r) {
  const g = pick(r, [5, 12, 18, 28]);
  const step = (100 + g) / gcd(100 + g, 2 * g);
  const cart = [{ price: (step * (2 * int(r, 0, 400) + 1)) / 100, quantity: 1, taxRate: g }];
  if (r() < 0.3) cart.push({ price: int(r, 1, 500), quantity: 1, taxRate: 0 });
  return { cart, taxMode: 'INCLUSIVE', discount: '' };
}

/** Bills worth keeping by hand. */
const BY_HAND = [
  // One price is a hair over 67.945. The server keeps it as sent, so the goods
  // less the discount are -0.00499999999988, not exactly half a paisa.
  {
    cart: [[287.09, 8, 18], [12.172, 120, 5], [237.32, 5, 18], [61.005, 17, 18], [67.94500000000001, 12, 28]]
      .map(([price, quantity, taxRate]) => ({ price, quantity, taxRate })),
    taxMode: 'EXCLUSIVE',
    discount: '6797.15',
  },
];

export function serverBills() {
  const set = (kind, seed, gen) => {
    const r = rng(seed);
    return Array.from({ length: EACH }, () => ({ kind, ...gen(r) }));
  };
  // The server has no field for a delivery fee or a service charge.
  const packet = (r) => {
    const { cart, taxMode, discount } = genStage2(r);
    return { cart, taxMode, discount };
  };
  return [
    ...BY_HAND.map((b) => ({ kind: 'by-hand', ...b })),
    ...set('any', 777001, genBill),
    ...set('packet', 777002, packet),
    ...set('typed', 777003, typed),
    ...set('half-paisa-gst', 777004, halfPaisaGst),
  ];
}

/** One batch of statements; its last SELECT returns the fixture as one JSON value. */
export function serverSql(bills) {
  const input = JSON.stringify(bills.map((b) => [
    b.taxMode,
    parseFloat(b.discount) || 0,
    b.cart.map((i) => ({ qty: i.quantity, unit_price: i.price, gst_rate: i.taxRate })),
  ]));
  return `CREATE TEMP TABLE b_in AS
SELECT o::int AS id, e->>0 AS m, (e->>1)::numeric AS d, e->2 AS l, public.till_bill_totals(e->2, (e->>1)::numeric, e->>0) AS r
  FROM jsonb_array_elements($j$${input}$j$::jsonb) WITH ORDINALITY x(e, o);
CREATE TEMP TABLE s_t AS SELECT id::text AS id, d AS discount, (m <> 'NONE') AS gst_after_discount FROM b_in;
CREATE TEMP TABLE si_t AS
SELECT b.id::text AS sale_id, k::int AS line_no, (z->>'qty')::numeric * (z->>'unit_price')::numeric AS line_total,
       (z->>'gst_rate')::numeric AS tax_rate, NULL::timestamptz AS deleted_at
  FROM b_in b, jsonb_array_elements(b.l) WITH ORDINALITY y(z, k);
CREATE INDEX ON s_t (id);
CREATE INDEX ON si_t (sale_id);
ANALYZE s_t;
ANALYZE si_t;
DO $x$
DECLARE
  sig text;
  f text;
BEGIN
  FOREACH sig IN ARRAY ARRAY['public.sale_order_discount_shares(text)', 'public.sale_gst_amount(text,text,numeric)'] LOOP
    f := pg_get_functiondef(sig::regprocedure);
    f := replace(f, 'public.sale_order_discount_shares', 'pg_temp.sale_order_discount_shares');
    f := replace(f, 'public.sale_gst_amount', 'pg_temp.sale_gst_amount');
    f := replace(f, 'public.sale_items', 'pg_temp.si_t');
    EXECUTE replace(f, 'public.sales', 'pg_temp.s_t');
  END LOOP;
END $x$;
SELECT jsonb_build_object(
  'functions', (SELECT jsonb_object_agg(proname, md5(prosrc)) FROM pg_proc
                 WHERE pronamespace = 'public'::regnamespace
                   AND proname IN ('till_bill_totals', 'sale_gst_amount', 'sale_order_discount_shares')),
  'bill', (SELECT string_agg((SELECT string_agg(round((r->>f)::numeric * 100)::bigint::text, ',' ORDER BY k)
                                FROM unnest(ARRAY['subtotal', 'discount', 'taxable', 'gst', 'total']) WITH ORDINALITY u(f, k)), ';' ORDER BY id) FROM b_in),
  'shares', (SELECT string_agg((SELECT string_agg(round((z->>'discount_share')::numeric * 100)::bigint::text, ',' ORDER BY k)
                                  FROM jsonb_array_elements(r->'lines') WITH ORDINALITY u(z, k)), ';' ORDER BY id) FROM b_in),
  'books_gst', (SELECT string_agg(round(pg_temp.sale_gst_amount(id::text, m, (r->>'total')::numeric) * 100)::bigint::text, ';' ORDER BY id) FROM b_in)
) AS answers;
`;
}
