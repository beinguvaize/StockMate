/**
 * A PROPOSAL for stage 3b, not a rule in use: nothing here is called by the app
 * or by the core.
 *
 * The price of one piece out of a pack is made by dividing: Rs 926.50 for 3 is
 * kept as 308.8333333333333. On a quotation, proforma, challan or Invoice only,
 * the web multiplies that back and gets what the shop means. The core reads the
 * digits literally, so a sum that is really x.50 comes out a hair under, and the
 * document a rupee less. There the core is wrong and the web right.
 *
 * Proposed, before the core's figure is ever shown:
 *  1. an optional whole number `price_per` beside `price` in the core's input
 *     (926.50 per 3), multiplied through as an exact fraction, never divided;
 *  2. the browser finds the fraction with `packPriceOf` below. It only accepts
 *     one that divides back to the very same number, so no price is changed;
 *  3. ONLY where the web's rule is the reference (estimate.rs). A bill keeps the
 *     literal digits: the server stores and multiplies those, and the core must
 *     agree with the server.
 */
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll } from 'vitest';
import { documentGst } from '../documentTotals';
import { toCoreEstimate } from './estimateShadow';
import { rng, pick, int, RATES } from './genBills';
import * as core from './pkg/bookledger_core_wasm.js';

beforeAll(() => { core.initSync({ module: readFileSync(fileURLToPath(new URL('./pkg/bookledger_core_wasm_bg.wasm', import.meta.url))) }); });

const MAX_PACK = 1000;

/** { paise, per }: the smallest pack this price was divided from, or null (use the digits as they are). */
function packPriceOf(price) {
  if (!/\.\d{5,}$/.test(String(price))) return null; // typed, or a pack that divides evenly
  for (let per = 2; per <= MAX_PACK; per += 1) {
    const paise = Math.round(price * per * 100);
    if (Number.isSafeInteger(paise) && paise / 100 / per === price) return { paise, per };
  }
  return null;
}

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
const literal = (price) => { const [i, f = ''] = String(price).split('.'); return { n: BigInt(i + f), d: 10n ** BigInt(f.length) }; };
const proposed = (price) => { const p = packPriceOf(price); return p ? { n: BigInt(p.paise), d: BigInt(p.per) * 100n } : literal(price); };

const web = (lines, mode) => { const g = documentGst(lines, true, '', '', mode); return { grand: Math.round(g.grandTotal), gst: Math.round(Number(g.totalTax.toFixed(2)) * 100) }; };
const now = (lines, mode) => { const e = JSON.parse(core.estimate_totals(JSON.stringify(toCoreEstimate(lines, { taxMode: mode }).est))).estimate; return { grand: Number(e.grand) / 100, gst: Number(e.gst) }; };

describe('proposal: a price divided out of a pack', () => {
  it('the case that was found: 45,471.50 is 45,472', () => {
    const lines = [{ qty: 30, rate: 8909 / 6, taxRate: 0 }, { qty: 3, rate: 926.5 / 3, taxRate: 0 }];
    expect(lines.map((l) => String(l.rate))).toEqual(['1484.8333333333333', '308.8333333333333']);
    expect(web(lines, 'INCLUSIVE').grand).toBe(45472);
    expect(now(lines, 'INCLUSIVE').grand).toBe(45471); // the core today
    expect(exact(lines.map((l) => ({ ...l, ...proposed(l.rate) })), 'INCLUSIVE').grand).toBe(45472);
  });

  it('a price that was typed is never read as a pack', () => {
    for (const p of [0, 5, 99.99, 0.335, 12.3456, 33.3333]) expect(packPriceOf(p)).toBe(null);
  });

  it('20,000 made-up documents: the proposal always gives what the shop means', () => {
    const r = rng(20270101); const off = { proposal: 0, coreGrand: 0, coreGst: 0, webGrand: 0, webGst: 0 };
    for (let i = 0; i < 20000; i += 1) {
      const lines = Array.from({ length: int(r, 1, 4) }, () => {
        const paise = pick(r, [int(r, 1, 9999) * 100, int(r, 1, 19999) * 50, int(r, 100, 999999)]);
        const per = pick(r, [1, 3, 6, 7, 9, 12, 24, 30, 48, 144]);
        return { qty: pick(r, [per, int(r, 1, 60)]), rate: paise / 100 / per, taxRate: pick(r, RATES), n: BigInt(paise), d: BigInt(per) * 100n };
      });
      const mode = pick(r, ['INCLUSIVE', 'EXCLUSIVE']);
      const want = exact(lines, mode);
      const p = exact(lines.map((l) => ({ ...l, ...proposed(l.rate) })), mode); const c = now(lines, mode); const w = web(lines, mode);
      if (p.grand !== want.grand || p.gst !== want.gst) off.proposal += 1;
      off.coreGrand += c.grand !== want.grand; off.coreGst += c.gst !== want.gst;
      off.webGrand += w.grand !== want.grand; off.webGst += w.gst !== want.gst;
    }
    // The web's rupee is always right; its GST and the core's are each a paisa off now and then.
    expect(off).toEqual({ proposal: 0, coreGrand: 289, coreGst: 174, webGrand: 0, webGst: 216 });
  }, 60000);
});
