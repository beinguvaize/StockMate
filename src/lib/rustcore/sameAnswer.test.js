import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll } from 'vitest';
import { computePosTotals } from '../../pages/sales/lib/posTotals';
import { compareBill } from './shadow';
import * as core from './pkg/bookledger_core_wasm.js';

/**
 * "Same answer": generated bills through BOTH the web's own POS totals
 * (computePosTotals) and the Rust core (the real .wasm in ./pkg), compared
 * paisa for paisa on what the POS shows.
 *
 * Neither side's maths is changed here (money rules are frozen). Where they
 * disagree, the class is listed in KNOWN with the smallest bill that shows it,
 * and this test fails only on a class that is NOT listed, or if a listed
 * example stops disagreeing.
 */

beforeAll(() => {
  const wasm = readFileSync(fileURLToPath(new URL('./pkg/bookledger_core_wasm_bg.wasm', import.meta.url)));
  core.initSync({ module: wasm });
});

// Seeded generator (mulberry32): the same bills on every run.
function rng(seed) {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = a;
    t = Math.imul(t ^ (t >>> 15), t | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}
const pick = (r, xs) => xs[Math.floor(r() * xs.length)];
const int = (r, lo, hi) => lo + Math.floor(r() * (hi - lo + 1));

const RATES = [0, 5, 12, 18, 28];
const MODES = ['INCLUSIVE', 'EXCLUSIVE', 'NONE'];

function genPrice(r) {
  switch (int(r, 0, 9)) {
    case 0: return int(r, 1, 9) / 100; // a few paise
    case 1: return int(r, 1, 99999) / 1000; // a typed 3-decimal price (x.xx5 cases)
    case 2: return int(r, 1, 999999) / 10000; // a packet price / conversion, 4 decimals
    case 3: return int(r, 1, 999) + 0.005 * pick(r, [1, 3, 9, 99]); // half-paisa endings
    case 4: return int(r, 1000, 9999999) / 100; // up to ₹99,999.99
    default: return int(r, 100, 99999) / 100; // ₹1.00 to ₹999.99
  }
}
function genQty(r) {
  switch (int(r, 0, 5)) {
    case 0: return int(r, 1, 999) / 1000; // grams
    case 1: return int(r, 1, 9999) / 1000; // weighed, up to 9.999
    case 2: return int(r, 1, 99) / 10;
    default: return int(r, 1, 24); // packets
  }
}
function genDiscount(r, cart) {
  const goods = cart.reduce((a, i) => a + i.price * i.quantity, 0);
  switch (int(r, 0, 7)) {
    case 0: case 1: return '';
    case 2: return String(int(r, 1, 99) / 100); // paise
    case 3: return String(int(r, 1, 50000) / 100);
    case 4: return (goods * (int(r, 1, 99) / 100)).toFixed(2); // a share of the bill
    case 5: return String(Math.round(goods * 100 + int(r, 0, 500)) / 100); // at or over the goods
    case 6: return String(int(r, 1, 9999) / 1000); // a 3-decimal discount typed in
    default: return String(int(r, 1, 999));
  }
}
function genBill(r) {
  const n = pick(r, [1, 1, 2, 2, 3, 4, 5, 8]);
  const cart = Array.from({ length: n }, () => ({ price: genPrice(r), quantity: genQty(r), taxRate: pick(r, RATES) }));
  return { cart, taxMode: pick(r, MODES), discount: genDiscount(r, cart) };
}

function run(bill) {
  const opts = { taxMode: bill.taxMode, discount: bill.discount };
  return compareBill(core, bill.cart, opts, computePosTotals(bill.cart, opts));
}

/**
 * Why a bill disagrees. First match wins; anything else is 'unexplained' and
 * fails the test.
 */
function causeOf(bill, res) {
  const typed = parseFloat(bill.discount);
  if (bill.taxMode === 'NONE' && Number.isFinite(typed) && Math.abs(typed * 100 - Math.round(typed * 100)) > 1e-6) {
    return 'none-subpaisa-discount';
  }
  if (res.core.total < 0 || (res.core.taxable ?? 0) < 0) return 'whole-bill-discount-half-paisa';
  if (res.fields.every((f) => Math.abs(res.web[f] - res.core[f]) === 1)) return 'float-half-paisa';
  return 'unexplained';
}
const sizeOf = (bill) => bill.cart.length * 1e9 + bill.cart.reduce((a, i) => a + i.price * i.quantity, 0);

/**
 * The known differences, each with the smallest bill that shows it (worked out
 * by hand from the generated ones). Which side follows the server's rule is in
 * the PR description; in short the core does in all three.
 */
const KNOWN = {
  // The web rounds binary doubles (Math.round(n * 100), toFixed): ₹1.005 is
  // 1.00499999... as a double, so it shows ₹1.00. The core rounds the exact
  // decimal half away from zero, as Postgres ROUND(numeric, 2) does: ₹1.01.
  // Any figure can be hit (item total, taxable, GST, total), always 1 paisa.
  'float-half-paisa': {
    bill: { cart: [{ price: 1.005, quantity: 1, taxRate: 0 }], taxMode: 'EXCLUSIVE', discount: '' },
    web: { total: 100 }, core: { total: 101 },
  },
  // NONE shops: posTotals subtracts the typed discount as typed (0.003) while
  // the row shows it rounded (₹0.00); the core takes GREATEST(ROUND(d, 2), 0),
  // the server's reading. 1.007 - 0.003 = 1.004 -> ₹1.00 vs 1.007 -> ₹1.01.
  'none-subpaisa-discount': {
    bill: { cart: [{ price: 1.007, quantity: 1, taxRate: 0 }], taxMode: 'NONE', discount: '0.003' },
    web: { total: 100 }, core: { total: 101 },
  },
  // A discount of the whole bill on goods worth a half paisa: the discount is
  // capped at the goods ROUNDED (₹0.03 for ₹0.025), so the exact total is
  // -₹0.005. The core rounds it away from zero to -₹0.01; the web's double is
  // -0.00499999... and shows ₹0.00. (Both sides CAN show -₹0.01: at ₹0.015 the
  // double rounds the same way. The rule allows a total below zero.)
  'whole-bill-discount-half-paisa': {
    bill: { cart: [{ price: 0.025, quantity: 1, taxRate: 0 }], taxMode: 'INCLUSIVE', discount: '0.03' },
    web: { total: 0, taxable: 0 }, core: { total: -1, taxable: -1 },
  },
};

const N = 5000;

describe('the Rust core and the web POS give the same bill totals', () => {
  it(`${N} generated bills: the same, or a known class of difference`, () => {
    const r = rng(20261213);
    const counts = { same: 0, different: 0, skipped: 0, 'core-error': 0 };
    const classes = {};
    for (let k = 0; k < N; k++) {
      const bill = genBill(r);
      const res = run(bill);
      counts[res.status] += 1;
      if (res.status === 'different') {
        const c = causeOf(bill, res);
        const cur = classes[c] || (classes[c] = { count: 0, smallest: null });
        cur.count += 1;
        if (!cur.smallest || sizeOf(bill) < sizeOf(cur.smallest.bill)) cur.smallest = { bill, fields: res.fields, web: res.web, core: res.core };
      }
    }
    // The run's own summary, for the record (vitest --silent=false shows it).
    process.stderr.write(`\n[same-answer] ${N} bills ${JSON.stringify(counts)}\n`);
    for (const [c, v] of Object.entries(classes)) process.stderr.write(`[same-answer] ${c}: ${v.count} ${JSON.stringify(v.smallest)}\n`);
    expect(counts.same + counts.different).toBe(N);
    expect(counts['core-error']).toBe(0);
    expect(counts.skipped).toBe(0);
    expect(Object.keys(classes).filter((c) => !(c in KNOWN))).toEqual([]);
    // Today's numbers; a change either way is worth a look.
    expect(counts).toEqual({ same: 4888, different: 112, skipped: 0, 'core-error': 0 });
  });

  for (const [name, k] of Object.entries(KNOWN)) {
    it(`known difference still shows: ${name}`, () => {
      const res = run(k.bill);
      expect(res.status).toBe('different');
      expect(causeOf(k.bill, res)).toBe(name);
      for (const f of Object.keys(k.web)) {
        expect([f, res.web[f]]).toEqual([f, k.web[f]]);
        expect([f, res.core[f]]).toEqual([f, k.core[f]]);
      }
    });
  }

  it('bills a person would type agree to the paisa', () => {
    // Whole rupees and whole paise, whole packets, every rate and mode, with and
    // without a discount: no half paisa anywhere, so no difference is allowed.
    const r = rng(7);
    let off = 0;
    let smallest = null;
    for (let k = 0; k < 2000; k++) {
      const n = int(r, 1, 6);
      const cart = Array.from({ length: n }, () => ({ price: int(r, 100, 99999) / 100, quantity: int(r, 1, 12), taxRate: pick(r, RATES) }));
      const goods = cart.reduce((a, i) => a + i.price * i.quantity, 0);
      const discount = pick(r, ['', '', String(int(r, 1, 500)), (goods / 10).toFixed(2)]);
      const bill = { cart, taxMode: pick(r, MODES), discount };
      const res = run(bill);
      if (res.status !== 'same') {
        off += 1;
        if (!smallest || sizeOf(bill) < sizeOf(smallest.bill)) smallest = { bill, fields: res.fields, web: res.web, core: res.core };
        // A whole-paisa bill can still meet the float class through GST (x.xx5
        // of GST): allow only that, and only by 1 paisa.
        expect(causeOf(bill, res)).toBe('float-half-paisa');
      }
    }
    process.stderr.write(`[same-answer] typed bills: 2000, ${off} differ (float-half-paisa) ${JSON.stringify(smallest)}\n`);
  });
});
