// Runs the WEB app's own money functions (copied read-only from src/lib, imports
// given .js extensions) over a set of carts and writes their answers as golden cases.
// usage: node make_golden.mjs <repo_root> <tmp_dir> <out.json>
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const [repo, tmp, out] = process.argv.slice(2);
fs.mkdirSync(tmp, { recursive: true });
for (const f of ['gstEngine', 'taxLine', 'orderDiscount', 'documentTotals', 'purchaseLineTax', 'gstDocument', 'gstStates']) {
  const src = fs.readFileSync(path.join(repo, 'src/lib', f + '.js'), 'utf8').replace(/from '\.\/(\w+)'/g, "from './$1.js'");
  fs.writeFileSync(path.join(tmp, f + '.mjs'.replace('.mjs', '.js')), src);
}
fs.writeFileSync(path.join(tmp, 'package.json'), '{"type":"module"}');
const imp = (f) => import(pathToFileURL(path.join(tmp, f + '.js')).href);
const { documentGst, documentFinalTotal } = await imp('documentTotals');
const { orderDiscountShares } = await imp('orderDiscount');
const { computePurchaseLineTax } = await imp('purchaseLineTax');
const { calculateGST } = await imp('gstEngine');

const pick = (g) => ({ subtotal: g.subtotal, discount: g.discount, taxable: g.taxable, cgst: g.cgst, sgst: g.sgst, igst: g.igst,
  totalTax: g.totalTax, roundOff: g.roundOff, grandTotal: g.grandTotal });

const cases = [];
const SHOP = 'Karnataka';
// 1) documentTotals.test.js pinned carts (want = figures pinned in the web test)
const pinned = [
  ['doc:intraExclusive', [{ qty: 4, rate: 2150, disc: 0, taxRate: 5 }, { qty: 3, rate: 2350, disc: 0, taxRate: 5 }, { qty: 30, rate: 168, disc: 0, taxRate: 0 }, { qty: 10, rate: 115, disc: 0, taxRate: 18 }], 'Karnataka', true, 'EXCLUSIVE', '', ''],
  ['doc:interstateWithChargesAndDiscount', [{ qty: 3, rate: 145, disc: 0, taxRate: 5 }, { qty: 2, rate: 76, disc: 10, taxRate: 18 }], 'Kerala', true, 'EXCLUSIVE', '50', '12.5'],
  ['doc:inclusiveWithCharges', [{ qty: 10, rate: 2150, disc: 0, taxRate: 5 }, { qty: 20, rate: 115, disc: 5, taxRate: 18 }], 'Karnataka', true, 'INCLUSIVE', '1000', ''],
  ['doc:nonGstChallan', [{ qty: 8, rate: 420, disc: 0, taxRate: 5 }, { qty: 24, rate: 145.5, disc: 2.5, taxRate: 5 }], 'Karnataka', false, 'EXCLUSIVE', '', '100'],
  ['doc:nonGstNoLineDiscount', [{ qty: 3, rate: 33.3, disc: 0, taxRate: 5 }], 'Karnataka', false, 'EXCLUSIVE', '20', '10'],
  ['doc:discountAboveTotal', [{ qty: 1.5, rate: 99.99, disc: 0, taxRate: 12 }], '', true, 'EXCLUSIVE', '', '500'],
  // hand-made edges
  ['edge:inclusive 18% single 100', [{ qty: 1, rate: 100, disc: 0, taxRate: 18 }], 'Karnataka', true, 'INCLUSIVE', '', ''],
  ['edge:inclusive 28% 99.99 x3', [{ qty: 3, rate: 99.99, disc: 0, taxRate: 28 }], 'Karnataka', true, 'INCLUSIVE', '', ''],
  ['edge:exclusive half-paisa cgst', [{ qty: 1, rate: 0.5, disc: 0, taxRate: 5 }, { qty: 1, rate: 10.1, disc: 0, taxRate: 5 }], 'Karnataka', true, 'EXCLUSIVE', '', ''],
  ['edge:interstate IGST 12%', [{ qty: 7, rate: 13.37, disc: 3, taxRate: 12 }], 'Tamil Nadu', true, 'EXCLUSIVE', '', ''],
  ['edge:decimal qty 0.333kg', [{ qty: 0.333, rate: 450, disc: 0, taxRate: 5 }, { qty: 1.25, rate: 64.4, disc: 0, taxRate: 0 }], 'Karnataka', true, 'EXCLUSIVE', '', ''],
  ['edge:NONE mode with taxRate', [{ qty: 2, rate: 49.95, disc: 10, taxRate: 18 }], 'Karnataka', true, 'NONE', '', ''],
  ['edge:round-off exactly .50 up', [{ qty: 1, rate: 10.5, disc: 0, taxRate: 0 }], 'Karnataka', true, 'EXCLUSIVE', '', ''],
  ['edge:3% gold', [{ qty: 1, rate: 65432.1, disc: 0, taxRate: 3 }], 'Karnataka', true, 'EXCLUSIVE', '', ''],
  ['edge:0.25% diamonds', [{ qty: 1, rate: 123456.78, disc: 0, taxRate: 0.25 }], 'Karnataka', true, 'EXCLUSIVE', '', ''],
  ['edge:mixed rates inclusive many lines', [5, 12, 18, 28, 0].map((r, i) => ({ qty: i + 1, rate: 19.99 * (i + 1), disc: i, taxRate: r })), 'Karnataka', true, 'INCLUSIVE', '15', '7.25'],
  ['edge:large bill 1 crore', [{ qty: 1000, rate: 9999.99, disc: 0, taxRate: 18 }], 'Karnataka', true, 'EXCLUSIVE', '', ''],
  ['edge:zero-qty line', [{ qty: 0, rate: 100, disc: 0, taxRate: 18 }, { qty: 1, rate: 1, disc: 0, taxRate: 18 }], 'Karnataka', true, 'EXCLUSIVE', '', ''],
];
for (const [name, lines, state, gstOn, mode, charges, bd] of pinned) {
  const g = documentGst(lines, gstOn, SHOP, state, mode);
  cases.push({ kind: 'doc', name, input: { lines, shop: SHOP, party: state, gstOn, mode, charges, billDiscount: bd },
    expect: { ...pick(g), final: documentFinalTotal(g, charges, bd), lines: g.items.map((i) => ({ taxable: i.taxable, cgst: i.cgst, sgst: i.sgst, igst: i.igst })) } });
}
// 2) bill (order) discount spread then GST on what is left: the EXCLUSIVE POS path
const od = [
  [[500, 500], 100], [[300, 100], 40], [[100, 100, 100], 10], [[1, 7], 1], [[100], -5], [[100, 50], 999], [[], 10], [[0, 0], 10],
  [[129.5, 18.75, 1000.01], 33.33], [[0.01, 0.01, 0.01], 0.02],
];
for (const [vals, d] of od) cases.push({ kind: 'odisc', name: `odisc:${JSON.stringify(vals)} - ${d}`, input: { values: vals, discount: d }, expect: orderDiscountShares(vals, d) });
const discCarts = [
  ['bill-disc:exclusive 2 lines 18/5', [{ qty: 2, rate: 250, taxRate: 18 }, { qty: 3, rate: 99.5, taxRate: 5 }], 47.5],
  ['bill-disc:exclusive 3 lines remainder', [{ qty: 1, rate: 100, taxRate: 12 }, { qty: 1, rate: 100, taxRate: 12 }, { qty: 1, rate: 100, taxRate: 28 }], 10],
  ['bill-disc:decimal qty', [{ qty: 1.75, rate: 88.8, taxRate: 5 }, { qty: 0.5, rate: 1200, taxRate: 18 }], 99.99],
];
for (const [name, lines, d] of discCarts) {
  const { shares } = orderDiscountShares(lines.map((l) => l.qty * l.rate), d);
  const items = lines.map((l, i) => ({ qty: l.qty, rate: l.rate, taxRate: l.taxRate, discountAbs: shares[i] }));
  const g = calculateGST(items, SHOP, SHOP, { taxMode: 'EXCLUSIVE' });
  cases.push({ kind: 'billdisc', name, input: { lines, billDiscount: d }, expect: { shares, ...pick(g) } });
}
// 3) shared purchase fixture (authoritative, web + phone both pass it); keep its own expect
const pf = JSON.parse(fs.readFileSync(path.join(repo, 'shared/fixtures/purchase_line_tax.json'), 'utf8'));
for (const c of pf.cases) {
  const got = computePurchaseLineTax(c.input);
  for (const k of Object.keys(c.expect)) if (JSON.stringify(got[k]) !== JSON.stringify(c.expect[k])) throw new Error('web disagrees with own fixture ' + c.why + ' ' + k);
  cases.push({ kind: 'purchase', name: 'purchase:' + c.why, input: c.input, expect: c.expect });
}
// 4) random carts (seeded LCG) to hunt float-vs-exact disagreements
let s = 20261212;
const rnd = () => ((s = (s * 1103515245 + 12345) % 2147483648) / 2147483648);
const RATES = [0, 0.25, 3, 5, 12, 18, 28];
for (let n = 0; n < 500; n++) {
  const k = 1 + Math.floor(rnd() * 6);
  const lines = [];
  for (let i = 0; i < k; i++) {
    const qty = rnd() < 0.3 ? Math.round(rnd() * 5000) / 1000 : 1 + Math.floor(rnd() * 20);
    const rate = Math.round(rnd() * 200000) / 100;
    const disc = rnd() < 0.3 ? [2.5, 5, 7.5, 10, 12.5, 33][Math.floor(rnd() * 6)] : 0;
    lines.push({ qty, rate, disc, taxRate: RATES[Math.floor(rnd() * RATES.length)] });
  }
  const mode = ['EXCLUSIVE', 'INCLUSIVE', 'NONE'][Math.floor(rnd() * 3)];
  const party = rnd() < 0.3 ? 'Kerala' : SHOP;
  const g = documentGst(lines, true, SHOP, party, mode);
  cases.push({ kind: 'doc', name: `random:${n}`, random: true, input: { lines, shop: SHOP, party, gstOn: true, mode, charges: '', billDiscount: '' },
    expect: { ...pick(g), final: documentFinalTotal(g, '', ''), lines: g.items.map((i) => ({ taxable: i.taxable, cgst: i.cgst, sgst: i.sgst, igst: i.igst })) } });
}
fs.writeFileSync(out, JSON.stringify({ about: 'Generated by make_golden.mjs from the web app src/lib functions (read-only copy). doc:* pinned carts are the ones documentTotals.test.js pins; purchase:* are shared/fixtures/purchase_line_tax.json verbatim.', cases }, null, 1));
console.log('cases', cases.length, 'non-random', cases.filter((c) => !c.random).length);
