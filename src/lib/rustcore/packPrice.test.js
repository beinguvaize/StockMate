/**
 * A price divided out of a pack (Rs 926.50 for 3 is kept as 308.8333333333333)
 * on a quotation, proforma, challan or Invoice only: the core is given the pack,
 * and for a pack of whole pieces its total is what the shop means. Packs of a
 * part, and prices already cut to 4 decimals, are not covered: CONVENTIONS.md,
 * "Pack prices: open". A bill's digits stay as they are.
 */
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll } from 'vitest';
import { documentGst } from '../documentTotals';
import { toCoreEstimate, packPriceOf } from './estimateShadow';
import { toCoreBill } from './shadow';
import { rng, pick, int, RATES } from './genBills';
import * as core from './pkg/bookledger_core_wasm.js';

beforeAll(() => { core.initSync({ module: readFileSync(fileURLToPath(new URL('./pkg/bookledger_core_wasm_bg.wasm', import.meta.url))) }); });

/** The document rule on exact fractions n/d: { grand (rupees), gst (paise) }. */
function exact(lines, mode) {
  let raw = [0n, 1n]; let gst = [0n, 1n];
  const plus = (a, b) => [a[0] * b[1] + b[0] * a[1], a[1] * b[1]];
  for (const { qty, taxRate, n, d } of lines) {
    const net = [BigInt(qty) * n, d]; const r = BigInt(taxRate);
    const g = mode === 'INCLUSIVE' ? [net[0] * r, net[1] * (100n + r)] : [net[0] * r, net[1] * 100n];
    gst = plus(gst, g); raw = plus(raw, mode === 'INCLUSIVE' ? net : plus(net, g));
  }
  const round = ([n, d], per) => Number((2n * n * per + d) / (2n * d));
  return { grand: round(raw, 1n), gst: round(gst, 100n) };
}

const web = (lines, mode) => { const g = documentGst(lines, true, '', '', mode); return { grand: Math.round(g.grandTotal), gst: Math.round(Number(g.totalTax.toFixed(2)) * 100) }; };
const rust = (lines, mode) => { const e = JSON.parse(core.estimate_totals(JSON.stringify(toCoreEstimate(lines, { taxMode: mode }).est))).estimate; return { grand: Number(e.grand) / 100, gst: Number(e.gst) }; };

describe('a price divided out of a pack', () => {
  it('the case that was found: 45,471.50 is 45,472', () => {
    const lines = [{ qty: 30, rate: 8909 / 6, taxRate: 0 }, { qty: 3, rate: 926.5 / 3, taxRate: 0 }];
    expect(lines.map((l) => String(l.rate))).toEqual(['1484.8333333333333', '308.8333333333333']);
    expect(web(lines, 'INCLUSIVE').grand).toBe(45472);
    expect(rust(lines, 'INCLUSIVE').grand).toBe(45472);
    expect(toCoreEstimate(lines).est.lines.map((l) => [l.price, l.price_per])).toEqual([['4454.50', 3], ['926.50', 3]]);
  });

  it('a price that was typed is never read as a pack; digits no pack gives go as they are', () => {
    for (const p of [0, 5, 99.99, 0.335, 12.3456, 33.3333, 3.141592653589793]) expect(packPriceOf(p)).toBe(null);
    expect(packPriceOf(67.94500000000001)).toEqual({ paise: 40767, per: 6 }); // 407.67 / 6
    expect(toCoreEstimate([{ qty: 1, rate: 3.141592653589793 }]).est.lines[0]).toMatchObject({ price: '3.141592653589793' });
  });

  // The server multiplies quantity by price for the bill's GST, refunds and till bills.
  it('a bill keeps its digits', () => {
    expect(toCoreBill([{ price: 926.5 / 3, quantity: 3, taxRate: 0 }]).bill.lines[0]).toMatchObject({ price: '308.8333333333333' });
    expect(toCoreBill([{ price: 926.5 / 3, quantity: 3, taxRate: 0 }]).bill.lines[0]).not.toHaveProperty('price_per');
  });

  it('20,000 made-up documents with packs of whole pieces: the core gives what the shop means', () => {
    const r = rng(20270101); const off = { coreGrand: 0, coreGst: 0, webGrand: 0, webGst: 0 };
    for (let i = 0; i < 20000; i += 1) {
      const lines = Array.from({ length: int(r, 1, 4) }, () => {
        const paise = pick(r, [int(r, 1, 9999) * 100, int(r, 1, 19999) * 50, int(r, 100, 999999)]);
        const per = pick(r, [1, 3, 6, 7, 9, 12, 24, 30, 48, 144]);
        return { qty: pick(r, [per, int(r, 1, 60)]), rate: paise / 100 / per, taxRate: pick(r, RATES), n: BigInt(paise), d: BigInt(per) * 100n };
      });
      const mode = pick(r, ['INCLUSIVE', 'EXCLUSIVE']);
      const want = exact(lines, mode); const c = rust(lines, mode); const w = web(lines, mode);
      off.coreGrand += c.grand !== want.grand; off.coreGst += c.gst !== want.gst;
      off.webGrand += w.grand !== want.grand; off.webGst += w.gst !== want.gst;
    }
    // On the digits alone the core was a rupee off on 289 of these, and its GST a paisa off on 174.
    expect(off).toEqual({ coreGrand: 0, coreGst: 0, webGrand: 0, webGst: 216 });
  }, 60000);
});
