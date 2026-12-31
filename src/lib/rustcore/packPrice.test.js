/**
 * A price divided out of a pack (Rs 926.50 for 3 is kept as 308.8333333333333)
 * on a quotation, proforma, challan or Invoice only: the core is given the pack,
 * and its total is what the shop means. So too for a pack of a part (100 for 0.15 kg)
 * and a price with GST taken out (100 / 1.18). Prices already cut to 4 decimals are
 * not covered: CONVENTIONS.md, "Pack prices". A bill's digits stay as they are.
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
    expect(packPriceOf(67.94500000000001)).toEqual({ paise: 13589, per: 2 }); // 407.67 / 6, the same as 135.89 / 2
    expect(toCoreEstimate([{ qty: 1, rate: 3.141592653589793 }]).est.lines[0]).toMatchObject({ price: '3.141592653589793' });
  });

  it('a part pack and GST taken out are fractions too', () => {
    expect(packPriceOf(100 / 0.15)).toEqual({ paise: 200000, per: 3 });
    expect(packPriceOf(100 / 1.18)).toEqual({ paise: 500000, per: 59 });
    expect(packPriceOf(99.99 / 0.35 / 1.18)).toEqual({ paise: 9999000, per: 413 });
    expect(packPriceOf(1e9 / 3)).toBe(null); // over Rs 10 crore for one piece: refused, as before
    expect(toCoreEstimate([{ qty: 1, rate: 1e9 / 3 }])).toEqual({ skip: 'price' });
  });

  it('where two packs fit the same digits it does not guess', () => {
    const rate = 98765432.1 / 1.18 / 0.917;
    expect(packPriceOf(rate)).toEqual({ unsure: true });
    expect(toCoreEstimate([{ qty: 1, rate }])).toEqual({ skip: 'pack-price' });
  });

  it('one piece of Rs 1 crore to 10 crore is not refused; from Rs 10 crore it is skipped', () => {
    expect(rust([{ qty: 1, rate: 45000000, taxRate: 0 }], 'EXCLUSIVE').grand).toBe(45000000);
    expect(toCoreEstimate([{ qty: 1, rate: 100000000 }])).toEqual({ skip: 'price' });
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

  // 20,000 documents of each kind. `size` is what the price is divided by, as [n, d];
  // the screen divides in binary, the judge in exact fractions.
  const gst = (r) => pick(r, [5, 12, 18, 28, 40]);
  const pieces = (r) => [pick(r, [1, 3, 6, 7, 9, 12, 24, 30, 48, 144]), 1];
  const paisas = (r) => pick(r, [int(r, 1, 9999) * 100, int(r, 1, 19999) * 50, int(r, 100, 999999)]);
  const KINDS = {
    'every pack size to 1,000': { size: (r) => [int(r, 2, 1000), 1] },
    'part packs, 0.15 to 0.90': { size: (r) => [int(r, 15, 90), 100] },
    'part packs to the gram': { size: (r) => [int(r, 1, 999), 1000] },
    'packs and a part, 1.001 to 9.999': { size: (r) => [int(r, 1001, 9999), 1000] },
    '18% GST taken out': { size: () => [1, 1], out: () => 18 },
    'any GST taken out': { size: () => [1, 1], out: gst },
    'GST taken out, then a pack of pieces': { size: pieces, out: gst },
    'GST taken out, then a part pack': { size: (r) => [int(r, 15, 90), 100], out: gst },
    // Rs 100 to 9,999 for a packet of any grams is up to Rs 1 crore a kilo: there two packs can fit the same digits.
    'GST taken out, then a part pack to the gram': { size: (r) => [int(r, 1, 999), 1000], out: gst, notCompared: 6773 },
    'the same, packets of Rs 5 to 100': { size: (r) => [int(r, 100, 999), 1000], out: gst, paise: (r) => int(r, 500, 10000) },
    'packs of Rs 10 crore to 90 crore': { size: (r) => [int(r, 10, 1000), 1], paise: (r) => int(r, 1e8, 9e8) * 100 + pick(r, [0, 50, int(r, 0, 99)]), webGrand: 8 }, // the web is a rupee short on 8 totals of Rs 400 crore and more
  };
  it.each(Object.entries(KINDS))('20,000 made-up documents, %s: the core gives what the shop means', (name, { size, out, paise: money = paisas, notCompared = 0, webGrand = 0 }) => {
    const r = rng(20270101); const off = { coreGrand: 0, coreGst: 0, webGrand: 0, notCompared: 0 };
    for (let i = 0; i < 20000; i += 1) {
      const lines = Array.from({ length: int(r, 1, 4) }, () => {
        const p = money(r); const [n, d] = size(r); const g = out ? out(r) : 0;
        const packs = int(r, 1, 6);
        const qty = pick(r, [Math.round((packs * n * 1000) / d), int(r, 1, 60) * 1000]); // thousandths: whole packs, or any number
        const typedSize = n / d;
        const rate = pick(r, g ? [p / 100 / (1 + g / 100) / typedSize, p / 100 / typedSize / (1 + g / 100), (p / (100 + g)) / typedSize] : [p / 100 / typedSize]);
        return { qty: qty / 1000, rate, taxRate: g || pick(r, RATES), milli: qty, n: BigInt(p) * BigInt(d) * 100n, d: 100n * BigInt(n) * BigInt(100 + g) * 1000n };
      });
      const mode = pick(r, ['INCLUSIVE', 'EXCLUSIVE']);
      if (toCoreEstimate(lines, { taxMode: mode }).skip) { off.notCompared += 1; continue; }
      const want = exact(lines.map((l) => ({ ...l, qty: l.milli })), mode); const c = rust(lines, mode); const w = web(lines, mode);
      off.coreGrand += c.grand !== want.grand; off.coreGst += c.gst !== want.gst; off.webGrand += w.grand !== want.grand;
    }
    expect(off).toEqual({ coreGrand: 0, coreGst: 0, webGrand, notCompared });
  }, 120000);
});
