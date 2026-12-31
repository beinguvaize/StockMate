import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll, beforeEach, afterEach, vi } from 'vitest';
import { documentGst, documentFinalTotal, estimateGrandTotal } from '../documentTotals';
import { toCoreEstimate, compareEstimate, shadowEstimate } from './estimateShadow';
import { shadowStats, FLAG_KEY, DEMO_TENANT_ID, __resetShadowForTests } from './shadow';
import { rng, pick, int, genPrice, genQty, genDiscount, RATES, MODES } from './genBills';
import * as core from './pkg/bookledger_core_wasm.js';

/** What New document saves for these lines, worked out by the page's own functions. */
function saved(doc, buyer = 'Kerala') {
  const gst = documentGst(doc.lines, doc.gstOn, 'Kerala', buyer, doc.taxMode);
  const final = documentFinalTotal(gst, doc.charges, doc.billDiscount);
  return { gst, total: estimateGrandTotal(doc.gstOn, gst, final, doc.charges, doc.billDiscount) };
}
const doc = (lines, extra = {}) => ({ lines, gstOn: true, taxMode: 'EXCLUSIVE', charges: '', billDiscount: '', ...extra });
const line = (qty, rate, taxRate = 18, disc = 0) => ({ qty, rate, taxRate, disc, name: 'x', productId: 'p' });

beforeAll(() => {
  core.initSync({ module: readFileSync(fileURLToPath(new URL('./pkg/bookledger_core_wasm_bg.wasm', import.meta.url))) });
});

describe('a quotation: the Rust core against the page', () => {
  it('6,000 made-up documents: the same, or off for one of two known reasons', () => {
    const r = rng(20261224);
    const n = {};
    const odd = [];
    for (let i = 0; i < 6000; i += 1) {
      const lines = Array.from({ length: int(r, 1, 8) }, () => line(
        genQty(r), genPrice(r), pick(r, RATES),
        pick(r, [0, 0, 0, 5, 10, 12.5, 33.33, 100, int(r, 1, 9999) / 100]),
      ));
      const cart = lines.map((l) => ({ price: l.rate, quantity: l.qty }));
      const d = doc(lines, {
        gstOn: int(r, 0, 5) > 0, taxMode: pick(r, MODES),
        charges: pick(r, ['', '', '50', '12.5', '99.99']), billDiscount: pick(r, ['', genDiscount(r, cart)]),
      });
      const c = compareEstimate(core, d, saved(d, pick(r, ['Kerala', 'Kerala', 'Goa', ''])));
      const k = c.status === 'different' ? c.cls : c.status;
      n[k] = (n[k] || 0) + 1;
      if (!['same', 'float-half-paisa', 'float-half-rupee'].includes(k)) odd.push({ d, c });
    }
    expect(odd.slice(0, 2)).toEqual([]);
    expect(n).toEqual({ same: 5892, 'float-half-paisa': 108 });
  }, 60000);

  it('prices with GST in them, a sum of exactly 50 paise: both go up', () => {
    // 5 x 284.90 = 1,424.50. The page takes the 5% out and adds it back, which gave
    // 1424.4999... and a rupee less until calculateGST rounded that first.
    const five = doc([line(5, 284.9, 5)], { taxMode: 'INCLUSIVE' });
    expect(compareEstimate(core, five, saved(five))).toMatchObject({ status: 'same', web: { total: 142500 } });
    const one = doc([line(1, 10.5, 5)], { taxMode: 'INCLUSIVE' });
    expect(compareEstimate(core, one, saved(one))).toMatchObject({ status: 'same', web: { total: 1100 } });
  });
});

describe('what the core is given', () => {
  it('numbers only; a document without GST goes as NONE; a line of nothing is left out', () => {
    expect(toCoreEstimate([line(2, 99.99, 18, 12.5), line(0, 5)], { charges: '50', billDiscount: '10.5' })).toEqual({ est: {
      tax_mode: 'EXCLUSIVE', charges: '50', bill_discount: '10.5', lines: [{ qty_milli: 2000, price_e4: 999900, gst_bp: 1800, discount_pct: '12.5' }],
    } });
    expect(toCoreEstimate([line(1, 10)], { gstOn: false }).est).toEqual({ tax_mode: 'NONE', lines: [{ qty_milli: 1000, price_e4: 100000, gst_bp: 0 }] });
  });
  it('what it cannot take is skipped with a reason', () => {
    const skip = (l, o) => toCoreEstimate([l], o).skip;
    expect([skip(line(1.2345, 1)), skip(line(-1, 1)), skip(line(1, -1)), skip(line(1, 1, 101)), skip(line(1, 1, 5, 101)), skip(line(1, 1, 5, -5)),
      skip(line(1, 1), { charges: -1 }), skip(line(1, 1), { billDiscount: -1 }), skip(line(0, 1)), skip(line(1, 1), { taxMode: 'X' })])
      .toEqual(['quantity', 'quantity', 'price', 'gst-rate', 'line-discount', 'line-discount', 'charges', 'discount', 'empty', 'tax-mode']);
  });
});

describe('the switch', () => {
  const memory = (init = {}) => { const m = new Map(Object.entries(init)); return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) }; };
  let warn;
  beforeEach(() => { __resetShadowForTests(); warn = vi.spyOn(console, 'warn').mockImplementation(() => {}); });
  afterEach(() => warn.mockRestore());

  it('off for any other shop and without the flag; counted as "estimate" when on', async () => {
    const d = doc([line(2, 100)]); const load = vi.fn(() => core);
    const on = memory({ [FLAG_KEY]: '1' });
    expect(await shadowEstimate('another-shop', d, saved(d), { storage: on, loadCore: load })).toEqual({ status: 'off' });
    expect(await shadowEstimate(DEMO_TENANT_ID, d, saved(d), { storage: memory(), loadCore: load })).toEqual({ status: 'off' });
    expect(load).not.toHaveBeenCalled();
    expect((await shadowEstimate(DEMO_TENANT_ID, d, saved(d), { storage: on, loadCore: load })).status).toBe('same');
    expect(shadowStats(on).where.estimate).toMatchObject({ compared: 1, same: 1 });
    expect(await shadowEstimate(DEMO_TENANT_ID, null, null, { storage: on, loadCore: load })).toMatchObject({ status: 'skipped' });
  });

  it('New document calls it for what it saves; a sales invoice is counted on its own', () => {
    const src = readFileSync(fileURLToPath(new URL('../../pages/documents/CreateDocument.jsx', import.meta.url)), 'utf8');
    expect(src.match(/shadowEstimate\(/g)).toHaveLength(1);
    expect(src).toMatch(/if \(cfg\.save === 'estimate' \|\| cfg\.save === 'manual'\) \{\n\s*shadowDoc\('estimate'\)/);
    expect(src.match(/shadowDoc\('sales-invoice'\)/g)).toHaveLength(1);
    // The invoice's total must be this rule. If it changes (#503), the check changes with it.
    expect(src).toContain('const finalTotal = documentFinalTotal(gst, charges, billDiscount);');
  });
});
