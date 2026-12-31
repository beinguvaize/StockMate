import { readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll, beforeEach, afterEach, vi } from 'vitest';
import { buildPurchaseBill } from '../purchaseGstBill';
import { toCorePurchase, comparePurchase, shadowPurchase } from './purchaseShadow';
import { purchaseCases, serverPurchasesSql } from './serverPurchases';
import answers from './__fixtures__/serverPurchaseAnswers.json';
import { shadowStats, FLAG_KEY, DEMO_TENANT_ID, __resetShadowForTests } from './shadow';
import * as core from './pkg/bookledger_core_wasm.js';

const file = (p) => fileURLToPath(new URL(p, import.meta.url));
const cases = purchaseCases();
if (process.env.RUST_PURCHASES_SQL) writeFileSync(process.env.RUST_PURCHASES_SQL, serverPurchasesSql(cases));

const SHOP = { tax_mode: 'EXCLUSIVE', gst_no: '32AAAAA0000A1Z5', state: 'Kerala' };
const doc = (lines, extra = {}) => ({ lines, gstOn: true, pricesIncludeGst: false, roundOff: '', serverReady: true, ...extra });
const line = (total_amount, tax_rate = '18') => ({ total_amount, tax_rate, linked_product_id: 'p' });
const build = (d) => buildPurchaseBill({
  lines: d.lines.map((l) => ({ amount: parseFloat(l.total_amount) || 0, rate: l.tax_rate })), business: SHOP,
  supplierGstin: '32BBBBB1111B1Z5', pricesIncludeGst: d.pricesIncludeGst, roundOff: d.roundOff, serverReady: d.serverReady,
});

beforeAll(() => { core.initSync({ module: readFileSync(file('./pkg/bookledger_core_wasm_bg.wasm')) }); });

describe('a purchase bill: the Rust core against the form', () => {
  it('3,000 made-up bills: the same, or a paisa a line from half a paisa', () => {
    const n = {};
    const odd = [];
    for (const { doc: d, built } of cases) {
      const c = comparePurchase(core, d, built);
      const k = c.status === 'different' ? c.cls : c.status;
      n[k] = (n[k] || 0) + 1;
      if (k !== 'same' && k !== 'float-half-paisa') odd.push({ d, c });
    }
    expect(odd.slice(0, 2)).toEqual([]);
    expect(n).toEqual({ same: 2918, 'float-half-paisa': 82 });
  });

  it('the GST claimed and the stock amount of every line: as the server works them out of the saved line', () => {
    const want = answers.lines.split(';');
    const off = [];
    let at = 0;
    for (const { doc: d, built } of cases) {
      const c = comparePurchase(core, d, built);
      const reply = JSON.parse(core.purchase_totals(JSON.stringify(toCorePurchase(d, built).bill)));
      reply.purchase.lines.forEach((l) => {
        const got = `${Math.min(Number(l.claimable), Math.max(0, Number(l.total)))},${l.stock}`;
        // Where the form saved other GST than the core has, the server read that.
        if (got !== want[at] && c.status === 'same') off.push({ d, got, want: want[at] });
        at += 1;
      });
    }
    expect(at).toBe(want.length);
    expect(off.slice(0, 2)).toEqual([]);
  });
});

describe('what the core is given', () => {
  it('numbers only; a line without a rate has none', () => {
    const d = doc([line('1000'), line('50.5', '')], { roundOff: '-0.4' });
    expect(toCorePurchase(d, build(d))).toEqual({ bill: {
      prices_include_gst: false, interstate: false, claimable: true, round_off_paise: -40, lines: [{ amount_paise: 100000, gst_bp: 1800 }, { amount_paise: 5050 }],
    } });
  });
  it('what it cannot take is skipped with a reason', () => {
    const skip = (lines, extra) => { const d = doc(lines, extra); return toCorePurchase(d, build(d)).skip; };
    expect([skip([line('1.005')]), skip([line('-1')]), skip([line('1', '0.125')]), skip([line('1')], { roundOff: '0.005' }), skip([line('1')], { roundOff: '2' }), skip([]), skip([line('1')], { serverReady: false })])
      .toEqual(['amount', 'amount', 'gst-rate', 'round-off', 'round-off', 'empty', 'old-server']);
  });
});

describe('the switch', () => {
  const memory = (init = {}) => { const m = new Map(Object.entries(init)); return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) }; };
  let warn;
  beforeEach(() => { __resetShadowForTests(); warn = vi.spyOn(console, 'warn').mockImplementation(() => {}); });
  afterEach(() => warn.mockRestore());

  it('off for any other shop and without the flag; counted as "purchase" when on', async () => {
    const d = doc([line('1000')]); const load = vi.fn(() => core);
    const on = memory({ [FLAG_KEY]: '1' });
    expect(await shadowPurchase('another-shop', d, build(d), { storage: on, loadCore: load })).toEqual({ status: 'off' });
    expect(await shadowPurchase(DEMO_TENANT_ID, d, build(d), { storage: memory(), loadCore: load })).toEqual({ status: 'off' });
    expect(load).not.toHaveBeenCalled();
    expect((await shadowPurchase(DEMO_TENANT_ID, d, build(d), { storage: on, loadCore: load })).status).toBe('same');
    expect(shadowStats(on).where.purchase).toMatchObject({ compared: 1, same: 1 });
    expect(await shadowPurchase(DEMO_TENANT_ID, null, null, { storage: on, loadCore: load })).toMatchObject({ status: 'skipped' });
  });

  it('both forms call it once, in save, with the figures they save', () => {
    for (const [f, built] of [['MultiPurchaseForm', 'built'], ['BillEditForm', 'b']]) {
      const src = readFileSync(file(`../../pages/purchases/components/${f}.jsx`), 'utf8');
      expect(src.match(/shadowPurchase\(/g)).toHaveLength(1);
      expect(src).toMatch(new RegExp(`const ${built} = billFor\\(\\w+\\);\\n\\s*shadowPurchase\\(business\\?\\.tenant_id, \\{ lines[^\\n]*\\}, ${built}\\);`));
    }
  });
});
