import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll, beforeEach, afterEach, vi } from 'vitest';
import { documentGst, documentFinalTotal, documentDiscountTotal } from '../documentTotals';
import { estimateEditBasis, estimateEditTotals } from '../estimateEdit';
import { counterInvoiceGst } from '../counterInvoice';
import {
  toCoreCounterInvoice, compareEstimateEdit, compareCounterInvoice, compareExpense, shadowEstimateEdit, shadowCounterInvoice, shadowExpense,
} from './savedShadow';
import { shadowEstimate } from './estimateShadow';
import { shadowStats, FLAG_KEY, DEMO_TENANT_ID, __resetShadowForTests } from './shadow';
import { rng, pick, int, genPrice, genQty, genDiscount, genBill, genStage2, RATES, MODES } from './genBills';
import * as core from './pkg/bookledger_core_wasm.js';

const file = (p) => fileURLToPath(new URL(p, import.meta.url));
beforeAll(() => { core.initSync({ module: readFileSync(file('./pkg/bookledger_core_wasm_bg.wasm')) }); });

// ── The judge: exact fractions, sharing nothing with the core or the web ────
const F = (n, d = 1n) => ({ n, d });
const of = (v) => { // a number as the text it is sent and stored as
  const [i, f = ''] = String(Number(v) || 0).split('.');
  return F(BigInt(i + f), 10n ** BigInt(f.length));
};
const add = (a, b) => F(a.n * b.d + b.n * a.d, a.d * b.d);
const sub = (a, b) => add(a, F(-b.n, b.d));
const mul = (a, b) => F(a.n * b.n, a.d * b.d);
const div = (a, b) => F(a.n * b.d, a.d * b.n);
const sum = (xs) => xs.reduce(add, F(0n));
/** Rounded half away from zero, in units of 1/per rupee. */
const round = (a, per) => {
  const n = a.n * per * 2n + (a.n < 0n ? -a.d : a.d);
  return Number(n / (a.d * 2n));
};
const paisa = (a) => round(a, 100n) || 0;
const rupee = (a) => F(BigInt(round(a, 1n)));

/** Lines [{ net, rate }] -> taxable value and GST. */
function judge(lines, mode) {
  const gst = sum(lines.map((l) => {
    const r = div(of(l.rate), F(100n));
    if (mode === 'NONE') return F(0n);
    return mode === 'INCLUSIVE' ? sub(l.net, div(l.net, add(F(1n), r))) : mul(l.net, r);
  }));
  const net = sum(lines.map((l) => l.net));
  const raw = mode === 'INCLUSIVE' ? net : add(net, gst);
  return { taxable: paisa(sub(raw, gst)), gst: paisa(gst), raw, half: paisa(div(gst, F(2n))), grand: paisa(rupee(raw)), round_off: paisa(sub(rupee(raw), raw)) };
}

/** Counts outcomes; the core must agree with the judge on every single case. */
function tally() {
  const n = {}; const coreWrong = []; const odd = []; let webWrong = 0;
  return {
    n, coreWrong, odd, webWrong: () => webWrong,
    add(c, want, input) {
      const k = c.status === 'different' ? c.cls : c.status;
      n[k] = (n[k] || 0) + 1;
      if (!c.core) { odd.push({ input, c }); return; }
      // The core's one known miss (sameAnswer.test.js): a whole bill given away says -0.01, not 0.
      if (k === 'whole-bill-discount-half-paisa') { expect([c.core.total, c.web.total, want.taxable]).toEqual([-1, 0, -1]); return; }
      if (Object.keys(want).some((f) => c.core[f] !== want[f])) coreWrong.push({ input, c, want });
      if (Object.keys(want).some((f) => c.web[f] !== want[f])) webWrong += 1;
      if (c.status === 'different' && !k.startsWith('float-half')) odd.push({ input, c });
    },
  };
}

const DISC = [0, 0, 0, 5, 10, 12.5, 33.33];
const genLine = (r) => ({ qty: genQty(r), rate: genPrice(r), disc: pick(r, DISC), taxRate: pick(r, RATES), name: 'x', productId: 'p' });

describe('an estimate that is edited', () => {
  it('3,000 made-up edits', () => {
    const r = rng(20261225); const t = tally();
    for (let i = 0; i < 3000; i += 1) {
      const lines = Array.from({ length: int(r, 1, 6) }, () => genLine(r));
      const mode = pick(r, MODES);
      const g = documentGst(lines, true, 'Kerala', 'Kerala', mode);
      const charges = pick(r, ['', '50', '12.5', '99.99']);
      const off = pick(r, ['', '10', '7.25', genDiscount(r, lines.map((l) => ({ price: l.rate, quantity: l.qty })))]);
      const saved = {
        items: g.items, taxable_amount: g.taxable, tax_total: g.totalTax, round_off: g.roundOff,
        discount_total: documentDiscountTotal(g, off), grand_total: documentFinalTotal(g, charges, off),
      };
      const basis = estimateEditBasis(saved, mode);
      const now = [...g.items.map((l) => (r() < 0.5 ? { ...l, qty: genQty(r) } : l)), ...(r() < 0.3 ? [{ id: 'q', name: 'y', qty: 1, rate: genPrice(r), taxRate: pick(r, RATES) }] : [])];
      const edit = estimateEditTotals(now, basis, 'Kerala', pick(r, ['Kerala', 'Goa']));
      const c = compareEstimateEdit(core, now, basis, edit);
      const goods = now.map((l) => mul(of(l.qty), of(l.rate)));
      const offs = now.map((l, k) => mul(goods[k], div(of(l.discountPercent), F(100n))));
      const j = judge(now.map((l, k) => ({ net: sub(goods[k], offs[k]), rate: l.taxRate })), basis.taxMode);
      const inter = edit.gst.isInterstate;
      const total = Math.max(0, j.grand + Math.round(basis.adjust * 100));
      t.add(c, {
        subtotal: paisa(sum(goods)), discount: paisa(sum(offs)), taxable: j.taxable, gst: j.gst,
        cgst: inter ? 0 : j.half, sgst: inter ? 0 : j.half, igst: inter ? j.gst : 0, grand: j.grand, round_off: j.round_off, total,
      }, { now, basis });
    }
    expect(t.coreWrong.slice(0, 2)).toEqual([]);
    expect(t.odd.slice(0, 2)).toEqual([]);
    expect({ ...t.n, webWrong: t.webWrong() }).toEqual({ same: 2935, 'float-half-paisa': 65, webWrong: 65 });
  }, 60000);
});

describe('the invoice the counter writes', () => {
  it('3,000 made-up bills with GST after the discount', () => {
    const r = rng(20261226); const t = tally();
    for (let i = 0; i < 3000; i += 1) {
      const b = r() < 0.7 ? genBill(r) : genStage2(r);
      const taxMode = pick(r, ['INCLUSIVE', 'EXCLUSIVE']);
      const sale = { items: b.cart, discount: b.discount, gstAfterDiscount: true };
      const gst = counterInvoiceGst(sale, { businessState: 'Kerala', clientState: pick(r, ['Kerala', 'Goa']), taxMode });
      const c = compareCounterInvoice(core, sale, taxMode, gst);
      // The shares are the core's: they are proven against the server's own answers (sameAnswer.test.js).
      const shares = c.core ? JSON.parse(core.bill_totals(JSON.stringify(toCoreCounterInvoice(sale, taxMode).bill))).totals.shares : [];
      const j = judge(b.cart.map((l, k) => ({ net: sub(mul(of(l.price), of(l.quantity)), F(BigInt(shares[k] || 0), 100n)), rate: l.taxRate })), taxMode);
      t.add(c, { taxable: j.taxable, gst: j.gst }, { sale, taxMode });
    }
    expect(t.coreWrong.slice(0, 2)).toEqual([]);
    expect(t.odd.slice(0, 2)).toEqual([]);
    expect({ ...t.n, webWrong: t.webWrong() }).toEqual({ same: 2967, 'float-half-paisa': 20, 'whole-bill-discount-half-paisa': 13, webWrong: 20 });
  }, 60000);

  it('a shop with no GST: 3,000 made-up bills, with and without a discount, whatever rate a product carries', () => {
    const r = rng(20261229); const t = tally(); let minusOne = 0;
    for (let i = 0; i < 3000; i += 1) {
      const b = r() < 0.7 ? genBill(r) : genStage2(r);
      const sale = { items: b.cart, discount: b.discount, gstAfterDiscount: pick(r, [true, false, undefined]) };
      const c = compareCounterInvoice(core, sale, 'NONE', counterInvoiceGst(sale, { taxMode: 'NONE' }));
      const goods = sum(b.cart.map((l) => mul(of(l.price), of(l.quantity))));
      const left = sub(goods, F(BigInt(paisa(of(b.discount))), 100n));
      const taxable = left.n > 0n ? paisa(left) : 0; // a discount of the whole bill, or more, leaves nothing
      minusOne += c.web.total === -1;
      t.add(c, { taxable, gst: 0, total: taxable, round_off: 0 }, sale);
    }
    expect(t.coreWrong.slice(0, 2)).toEqual([]);
    expect(t.odd.slice(0, 2)).toEqual([]);
    // The core is right on all. The web is a paisa off on goods that end in half a
    // paisa. A bill given away whole is 0 in both.
    expect(minusOne).toBe(0);
    expect({ ...t.n, webWrong: t.webWrong() }).toEqual({ same: 2958, 'float-half-paisa': 42, webWrong: 42 });
  }, 60000);

  it('a shop with no GST: 3,000 made-up bills, with and without a discount, whatever rate a product carries', () => {
    const r = rng(20261229); const t = tally(); let minusOne = 0;
    for (let i = 0; i < 3000; i += 1) {
      const b = r() < 0.7 ? genBill(r) : genStage2(r);
      const sale = { items: b.cart, discount: b.discount, gstAfterDiscount: pick(r, [true, false, undefined]) };
      const c = compareCounterInvoice(core, sale, 'NONE', counterInvoiceGst(sale, { taxMode: 'NONE' }));
      const goods = sum(b.cart.map((l) => mul(of(l.price), of(l.quantity))));
      const left = sub(goods, F(BigInt(paisa(of(b.discount))), 100n));
      const taxable = left.n > 0n ? paisa(left) : 0; // a discount of the whole bill, or more, leaves nothing
      minusOne += c.web.total === -1;
      t.add(c, { taxable, gst: 0, total: taxable, round_off: 0 }, sale);
    }
    expect(t.coreWrong.slice(0, 2)).toEqual([]);
    expect(t.odd.slice(0, 2)).toEqual([]);
    // The core is right on all. The web is a paisa off on goods that end in half a
    // paisa; 5 of these are a bill given away whole, where its invoice says -0.01.
    expect(minusOne).toBe(5);
    expect({ ...t.n, webWrong: t.webWrong() }).toEqual({ same: 2953, 'float-half-paisa': 47, webWrong: 47 });
  }, 60000);

  it('3,000 made-up bills of the old rule', () => {
    const r = rng(20261227); const t = tally();
    for (let i = 0; i < 3000; i += 1) {
      const { cart } = r() < 0.7 ? genBill(r) : genStage2(r);
      const sale = { items: cart, discount: '' };
      const c = compareCounterInvoice(core, sale, 'EXCLUSIVE', counterInvoiceGst(sale));
      const j = judge(cart.map((l) => ({ net: mul(of(l.price), of(l.quantity)), rate: l.taxRate })), 'INCLUSIVE');
      t.add(c, { taxable: j.taxable, gst: j.gst, total: j.grand, round_off: j.round_off }, sale);
    }
    expect(t.coreWrong.slice(0, 2)).toEqual([]);
    expect(t.odd.slice(0, 2)).toEqual([]);
    expect({ ...t.n, webWrong: t.webWrong() }).toEqual({ same: 2942, 'float-half-paisa': 55, 'float-half-rupee': 3, webWrong: 58 });
  }, 60000);
});

/** ExpenseForm's own line (expenseFrom), pinned to the source below. */
const formGst = (amount, r) => +(amount - amount / (1 + r / 100)).toFixed(2);

describe('the GST inside an expense', () => {
  it('3,000 made-up amounts', () => {
    const r = rng(20261228); const t = tally();
    for (let i = 0; i < 3000; i += 1) {
      const amount = pick(r, [int(r, 1, 50000), int(r, 100, 9999999) / 100, int(r, 1, 2000) * 10.5]);
      const gst_rate = pick(r, [5, 12, 18, 28]);
      const e = { amount, gst_rate, gst_amount: formGst(amount, gst_rate) };
      t.add(compareExpense(core, e), { gst: judge([{ net: of(amount), rate: gst_rate }], 'INCLUSIVE').gst }, e);
    }
    expect(t.coreWrong.slice(0, 2)).toEqual([]);
    expect(t.odd.slice(0, 2)).toEqual([]);
    expect({ ...t.n, webWrong: t.webWrong() }).toEqual({ same: 2998, 'float-half-paisa': 2, webWrong: 2 });
  });
  it('the form still works it out that way', () => {
    expect(readFileSync(file('../../components/expenses/ExpenseForm.jsx'), 'utf8')).toContain('+(amount - amount / (1 + r / 100)).toFixed(2)');
  });
});

describe('the switch', () => {
  const memory = (init = {}) => { const m = new Map(Object.entries(init)); return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) }; };
  let warn;
  beforeEach(() => { __resetShadowForTests(); warn = vi.spyOn(console, 'warn').mockImplementation(() => {}); });
  afterEach(() => warn.mockRestore());

  const line = { id: 'p', name: 'Rice', qty: 2, rate: 100, taxRate: 5 };
  const basis = { taxMode: 'EXCLUSIVE', adjust: -10, lineDiscount: 0, discountTotal: 10 };
  const sale = { items: [{ name: 'Rice', price: 100, quantity: 2, taxRate: 5 }], discount: '10', gstAfterDiscount: true };
  const gst = documentGst([line], true, '', '', 'EXCLUSIVE');
  const calls = {
    'estimate-edit': (t, d) => shadowEstimateEdit(t, [line], basis, estimateEditTotals([line], basis, '', ''), d),
    'counter-invoice': (t, d) => shadowCounterInvoice(t, sale, 'EXCLUSIVE', counterInvoiceGst(sale), d),
    expense: (t, d) => shadowExpense(t, { amount: 118, gst_rate: 18, gst_amount: 18, note: 'secret' }, d),
    'sales-invoice': (t, d) => shadowEstimate(t, { lines: [line], gstOn: true, taxMode: 'EXCLUSIVE' }, { gst, total: gst.grandTotal }, d, 'sales-invoice'),
  };
  it.each(Object.keys(calls))('%s: nothing is loaded when off; counted on its own when on', async (where) => {
    const load = vi.fn(() => core);
    const on = memory({ [FLAG_KEY]: '1' });
    expect(await calls[where]('another-shop', { storage: on, loadCore: load })).toEqual({ status: 'off' });
    expect(await calls[where](DEMO_TENANT_ID, { storage: memory(), loadCore: load })).toEqual({ status: 'off' });
    expect(load).not.toHaveBeenCalled();
    expect(await calls[where](DEMO_TENANT_ID, { storage: on, loadCore: load })).toMatchObject({ status: 'same' });
    expect(shadowStats(on).where[where]).toMatchObject({ compared: 1, same: 1 });
  });
  it('bad input never throws', async () => {
    const d = { storage: memory({ [FLAG_KEY]: '1' }), loadCore: () => core };
    expect(await shadowEstimateEdit(DEMO_TENANT_ID, null, null, null, d)).toMatchObject({ status: 'skipped' });
    expect(await shadowCounterInvoice(DEMO_TENANT_ID, null, null, null, d)).toMatchObject({ status: 'skipped' });
    expect(await shadowExpense(DEMO_TENANT_ID, null, d)).toEqual({ status: 'off' });
    expect(await shadowExpense(DEMO_TENANT_ID, { amount: -5, gst_rate: 18 }, d)).toMatchObject({ status: 'skipped' });
  });
  it('each page calls it once, and never waits for it', () => {
    const page = { shadowEstimateEdit: 'components/estimates/EstimateEditor.jsx', shadowCounterInvoice: 'pages/sales/index.jsx', shadowExpense: 'components/expenses/ExpenseForm.jsx' };
    for (const [fn, p] of Object.entries(page)) {
      const src = readFileSync(file(`../../${p}`), 'utf8');
      expect(src.match(new RegExp(`${fn}\\(`, 'g'))).toHaveLength(1);
      expect(src).not.toMatch(new RegExp(`(await|=) ${fn}\\(`));
    }
  });
});
