/**
 * Bills and returns of the shapes a shop really makes, through the web's own
 * sums and the Rust core (the real .wasm), with a JUDGE between them: the
 * server's rule worked out here on exact fractions, from neither side's code,
 * and itself held to the server's recorded answers first.
 *
 * sameAnswer.test.js draws prices and quantities from all over. These are the
 * shapes it does not draw: every GST rate a product can carry (0.25, 3 and 40
 * as well), weights to the gram on kilo prices (0.125, 1.005), labels a scale
 * printed with the price in them, baskets of up to 60 lines, a discount that
 * brings the bill down to a round sum, and a bill that goes back in parts.
 *
 * Neither side is changed here. The core must be the judge on every figure. The
 * web must be too, or one paisa off a sum that stands exactly on half a paisa.
 */
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll } from 'vitest';
import { computePosTotals } from '../../pages/sales/lib/posTotals';
import { documentGst, documentFinalTotal, estimateGrandTotal } from '../documentTotals';
import { quantityFrom } from '../scaleBarcode';
import { compareBill } from './shadow';
import { compareReturn } from './returnShadow';
import { compareEstimate } from './estimateShadow';
import { rng, pick, int, MODES } from './genBills';
import { serverBills } from './serverBills';
import { serverReturns } from './serverReturns';
import billAnswers from './__fixtures__/serverAnswers.json';
import returnAnswers from './__fixtures__/serverReturnAnswers.json';
import * as core from './pkg/bookledger_core_wasm.js';

beforeAll(() => {
  core.initSync({ module: readFileSync(fileURLToPath(new URL('./pkg/bookledger_core_wasm_bg.wasm', import.meta.url))) });
});

// ── Exact fractions [n, d], d > 0 ───────────────────────────────────────────

const ZERO = [0n, 1n];
const gcd = (a, b) => { let [x, y] = [a < 0n ? -a : a, b]; while (y) [x, y] = [y, x % y]; return x; };
const frac = (n, d) => { const g = gcd(n, d) || 1n; return [n / g, d / g]; };
const add = (a, b) => frac(a[0] * b[1] + b[0] * a[1], a[1] * b[1]);
const sub = (a, b) => add(a, [-b[0], b[1]]);
const mul = (a, b) => frac(a[0] * b[0], a[1] * b[1]);
const div = (a, b) => frac(a[0] * b[1], a[1] * b[0]);
const sum = (xs) => xs.reduce(add, ZERO);
const less = (a, b) => a[0] * b[1] < b[0] * a[1];
/** A number as the server gets it: its decimal text. */
const dec = (v) => {
  const m = /^(\d+)(?:\.(\d+))?$/.exec(String(v));
  if (!m) throw new Error(`not plain digits: ${v}`);
  return frac(BigInt(m[1] + (m[2] || '')), 10n ** BigInt((m[2] || '').length));
};
/** Rupees to whole paise, half away from zero: Postgres ROUND(x, 2). */
const paise = ([n, d]) => { const a = ((n < 0n ? -n : n) * 200n + d) / (2n * d); return n < 0n ? -a : a; };
const rupees = (p) => frac(p, 100n);
const onHalf = ([n, d]) => { const x = frac(n * 100n, d); return x[1] === 2n; };

const rateOf = (l) => div(dec(l.taxRate), [100n, 1n]);
const valueOf = (l) => mul(dec(l.quantity), dec(l.price));
const gstOn = (net, l, mode) => {
  if (mode === 'NONE') return ZERO;
  const onTop = mul(net, rateOf(l));
  return mode === 'INCLUSIVE' ? div(onTop, add([1n, 1n], rateOf(l))) : onTop;
};

/** till_bill_totals (20270184): each figure before its one rounding, and each line's share of the discount in paise. */
function judgeBill({ cart, taxMode, discount }) {
  const values = cart.map(valueOf);
  const goods = sum(values);
  const typed = discount === '' ? 0n : paise(dec(discount));
  const cap = taxMode === 'NONE' ? goods : rupees(paise(goods));
  const d = less(cap, rupees(typed)) ? cap : rupees(typed);
  const shares = values.map(() => ZERO);
  if (taxMode !== 'NONE' && d[0] > 0n) {
    values.slice(0, -1).forEach((v, i) => { shares[i] = rupees(paise(div(mul(d, v), goods))); });
    shares[values.length - 1] = sub(d, sum(shares));
  }
  const gst = sum(cart.map((l, i) => gstOn(sub(values[i], shares[i]), l, taxMode)));
  const net = sub(goods, d);
  const f = { subtotal: goods, discount: d, gst, total: taxMode === 'EXCLUSIVE' ? add(net, gst) : net };
  if (taxMode !== 'NONE') f.taxable = taxMode === 'INCLUSIVE' ? sub(net, gst) : net;
  return f;
}

/** The rule of 20270171 for units that go back: a product's share per unit, two roundings where GST is on top. */
function judgeReturn({ sale, lines, taxMode }) {
  const values = sale.items.map((i) => valueOf({ quantity: i.quantity, price: i.rate }));
  const goods = sum(values);
  const off = sale.discount ? rupees(paise(dec(sale.discount))) : ZERO;
  const d = less(goods, off) ? goods : off;
  const shares = values.slice(0, -1).map((v) => rupees(paise(div(mul(d, v), goods))));
  shares.push(sub(d, sum(shares)));
  const terms = new Map();
  sale.items.forEach((i, k) => {
    const t = terms.get(i.id) || { qty: ZERO, share: ZERO, taxRate: i.taxRate };
    terms.set(i.id, { ...t, qty: add(t.qty, dec(i.quantity)), share: add(t.share, shares[k]) });
  });
  const nets = lines.map((l) => {
    const v = valueOf({ quantity: l.quantity, price: l.rate });
    const t = terms.get(l.id);
    // The last line's share holds the rounding of the others and can fall below nothing: then it has none.
    const part = t.share[0] > 0n ? rupees(paise(div(mul(dec(l.quantity), t.share), t.qty))) : ZERO;
    return { taxRate: t.taxRate, net: sub(v, less(v, part) ? v : part) };
  });
  const net = sum(nets.map((n) => n.net));
  return { net, gst: sum(nets.map((n) => gstOn(n.net, n, taxMode))) };
}

// ── What shops sell ─────────────────────────────────────────────────────────

/** The GST rates a product can carry. genBills' RATES has the five of the sales screen's list. */
const RATES = [0, 0.25, 3, 5, 12, 18, 28, 40];
const KILO = [32, 45.5, 48, 60, 72.5, 99, 120, 139.9, 189.99, 240, 285, 460.75, 780, 1250];
const WEIGHTS = [0.005, 0.05, 0.1, 0.125, 0.25, 0.375, 0.5, 0.625, 0.75, 1.005, 1.125, 2.5, 5.005, 10.125];
const PACKET = [5, 10, 20, 42, 49.5, 99, 99.99, 149, 235, 399, 1049.95];

const weighed = (r) => ({ price: pick(r, KILO), quantity: pick(r, [pick(r, WEIGHTS), int(r, 5, 25000) / 1000]), taxRate: pick(r, RATES) });
const packet = (r) => ({ price: pick(r, [pick(r, PACKET), int(r, 100, 250000) / 100]), quantity: int(r, 1, 24), taxRate: pick(r, RATES) });
/** A label the scale printed with the price in it: the web divides it back to a weight. */
const label = (r) => {
  const price = pick(r, KILO);
  const lineTotal = pick(r, [int(r, 500, 99999) / 100, int(r, 5, 999)]);
  return { price, quantity: quantityFrom({ lineTotal }, price), taxRate: pick(r, RATES) };
};
const mixed = (r) => pick(r, [weighed, packet, packet, label])(r);
const some = (r, lo, hi, of) => Array.from({ length: int(r, lo, hi) }, () => of(r));

/** None, a round sum, a percentage, or what brings the bill down to a whole rupee, ten or hundred. */
function discountOn(r, cart, taxMode) {
  const goods = cart.reduce((a, l) => a + l.price * l.quantity, 0);
  const total = computePosTotals(cart, { taxMode }).total;
  const step = pick(r, [1, 10, 100]);
  return pick(r, ['', '', String(int(r, 1, 50)), (goods * pick(r, [0.02, 0.05, 0.1, 0.125])).toFixed(2), (total - Math.floor(total / step) * step).toFixed(2)]);
}
const billOf = (r, cart) => { const taxMode = pick(r, MODES); return { cart, taxMode, discount: discountOn(r, cart, taxMode) }; };

/** [bills, their lines, what is seen today: a change either way is worth a look]. `total` is how many of the half paisa ones have it on the total. */
const SHAPES = {
  'weighed goods': [5000, (r) => some(r, 1, 6, weighed), { same: 4846, 'half a paisa': 154, total: 139 }],
  'labels with the price in them': [5000, (r) => some(r, 1, 6, label), { same: 4892, 'half a paisa': 108, total: 93 }],
  'packets at every GST rate': [5000, (r) => some(r, 1, 8, packet), { same: 4988, 'half a paisa': 12, total: 12 }],
  'a mixed basket of up to 60 lines': [1500, (r) => some(r, 9, 60, mixed), { same: 1494, 'half a paisa': 6, total: 6 }],
};

const FIGURES = ['subtotal', 'discount', 'taxable', 'gst', 'total'];

/** The refund and its GST in paise: rounded apart where GST is on top. */
function refundOf({ net, gst }, taxMode) {
  const g = Number(paise(gst));
  return { total: Number(paise(net)) + (taxMode === 'EXCLUSIVE' ? g : 0), gst: g };
}

/** One bill three ways. Which figures the web has off the judge, and whether half a paisa explains each. */
function holdBill(bill) {
  const opts = { taxMode: bill.taxMode, discount: bill.discount };
  const res = compareBill(core, bill.cart, opts, computePosTotals(bill.cart, opts));
  expect([res.status, bill]).toEqual([expect.stringMatching(/^(same|different)$/), bill]);
  const exact = judgeBill(bill);
  const off = [];
  for (const k of FIGURES.filter((f) => f in exact)) {
    const want = Number(paise(exact[k]));
    if (res.core[k] !== want) return { core: { k, got: res.core[k], want, bill } };
    if (res.web[k] !== want) off.push({ k, by: res.web[k] - want, half: onHalf(exact[k]) });
  }
  return { off };
}

const rows = (s) => s.split(';').map((x) => x.split(',').map(Number));

describe('the judge', () => {
  it('gives the server\'s recorded answer for every bill', () => {
    const want = rows(billAnswers.bill);
    const off = [];
    serverBills().forEach((b, i) => {
      const f = judgeBill(b);
      const got = [f.subtotal, f.discount, f.taxable ?? f.total, f.gst, f.total].map((x) => Number(paise(x)));
      if (got.join() !== want[i].join()) off.push({ i, b, got, want: want[i] });
    });
    expect(want.length).toBeGreaterThan(3000);
    expect(off.slice(0, 2)).toEqual([]);
  }, 120000);

  it('and for every return of a bill with GST after the discount', () => {
    const want = rows(returnAnswers.refund);
    const off = [];
    let held = 0;
    serverReturns().forEach((c, i) => {
      if (!c.sale.gst_after_discount || c.before) return; // the judge knows no closing
      held += 1;
      const { total, gst } = refundOf(judgeReturn(c), c.taxMode);
      if (total !== want[i][0] || gst !== want[i][1]) off.push({ i, c, total, gst, want: want[i] });
    });
    expect(held).toBeGreaterThan(2000);
    expect(off.slice(0, 2)).toEqual([]);
  }, 120000);
});

describe('bills of real shapes: the web, the core and the judge', () => {
  for (const [name, [n, cartOf, today]] of Object.entries(SHAPES)) {
    it(`${n} bills: ${name}`, () => {
      const r = rng(20261227);
      const seen = { same: 0, 'half a paisa': 0, total: 0 };
      const odd = [];
      for (let i = 0; i < n; i += 1) {
        const bill = billOf(r, cartOf(r));
        const h = holdBill(bill);
        if (h.core) odd.push(h);
        else if (!h.off.length) seen.same += 1;
        else if (h.off.every((o) => o.half && Math.abs(o.by) === 1)) {
          seen['half a paisa'] += 1;
          if (h.off.some((o) => o.k === 'total')) seen.total += 1;
        } else odd.push({ bill, off: h.off });
      }
      expect(odd.slice(0, 2)).toEqual([]);
      expect(seen).toEqual(today);
    }, 120000);
  }
});

/** A bill of these goods, and all of it back in up to four parts. Weights go back to the gram. */
function inParts(r) {
  const cart = some(r, 1, 6, mixed);
  const taxMode = pick(r, ['EXCLUSIVE', 'INCLUSIVE']);
  const items = cart.map((l, i) => ({ id: i > 0 && r() < 0.15 ? 'p0' : `p${i}`, quantity: l.quantity, rate: l.price, taxRate: l.taxRate }));
  const sale = { items, discount: parseFloat(discountOn(r, cart, taxMode)) || 0, gst_after_discount: true };
  const left = items.map((i) => Math.round(i.quantity * 1000));
  const parts = [];
  const last = int(r, 1, 4);
  for (let p = 1; p <= last; p += 1) {
    const lines = [];
    items.forEach((it, i) => {
      const whole = Number.isInteger(it.quantity) ? 1000 : 1;
      const back = p === last ? left[i] : int(r, 0, left[i] / whole) * whole;
      left[i] -= back;
      if (back) lines.push({ id: it.id, quantity: back / 1000, rate: it.rate, taxRate: it.taxRate });
    });
    if (lines.length) parts.push({ sale, lines, taxMode });
  }
  return parts;
}

describe('a bill that goes back in parts: the web, the core and the judge', () => {
  it('4000 bills, every part: never a paisa apart', () => {
    const r = rng(20261228);
    let same = 0;
    const odd = [];
    for (let i = 0; i < 4000; i += 1) {
      for (const part of inParts(r)) {
        const res = compareReturn(core, part.sale, part.lines, part.taxMode);
        const want = refundOf(judgeReturn(part), part.taxMode);
        const alike = (side) => side?.total === want.total && side?.gst === want.gst;
        if (res.status === 'same' && alike(res.web) && alike(res.core)) same += 1;
        else odd.push({ part, res, want });
      }
    }
    expect(odd.slice(0, 2)).toEqual([]);
    expect(same).toBe(9732);
  }, 120000);
});

describe('a quotation of real shapes, rounded to the rupee', () => {
  it('5000 documents: the web, the core and the judge', () => {
    const r = rng(20261229);
    const seen = {};
    const odd = [];
    for (let i = 0; i < 5000; i += 1) {
      const lines = some(r, 1, 12, mixed).map((l) => ({ name: 'x', productId: 'p', qty: l.quantity, rate: l.price, taxRate: l.taxRate, disc: 0 }));
      const doc = { lines, gstOn: true, taxMode: pick(r, MODES), charges: pick(r, ['', '50', '12.5']), billDiscount: pick(r, ['', '5', '10.25']) };
      const gst = documentGst(lines, true, 'Kerala', 'Kerala', doc.taxMode);
      const total = estimateGrandTotal(true, gst, documentFinalTotal(gst, doc.charges, doc.billDiscount), doc.charges, doc.billDiscount);
      const c = compareEstimate(core, doc, { gst, total });
      const cart = lines.map((l) => ({ price: l.rate, quantity: l.qty, taxRate: l.taxRate }));
      const [n, d] = judgeBill({ cart, taxMode: doc.taxMode, discount: '' }).total;
      const want = add([(2n * n + d) / (2n * d), 1n], sub(dec(doc.charges || 0), dec(doc.billDiscount || 0)));
      const k = c.status === 'different' ? c.cls : c.status;
      seen[k] = (seen[k] || 0) + 1;
      const rupee = Math.max(0, Number(paise(want)));
      if (c.core?.total !== rupee || c.web?.total !== rupee || !['same', 'float-half-paisa'].includes(k)) odd.push({ doc, c, want: String(want) });
    }
    expect(odd.slice(0, 2)).toEqual([]);
    expect(seen).toEqual({ same: 4784, 'float-half-paisa': 216 });
  }, 120000);
});
