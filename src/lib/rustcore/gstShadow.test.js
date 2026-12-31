import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll, beforeEach, afterEach, vi } from 'vitest';
import { buildGSTR3B, buildItcLedger, gstr1FromServer } from '../../utils/gstReporting';
import { tieoutRowsOf } from '../../components/reports/gstr3bScreen';
import { gstr1Totals } from '../../components/reports/gstr1Figures';
import { toCoreGstr3b, compareGstr3b, shadowGstr3b, toCoreGstr1, compareGstr1, shadowGstr1 } from './gstShadow';
import { shadowStats, shadowDifferences, FLAG_KEY, DEMO_TENANT_ID, __resetShadowForTests } from './shadow';
import { rng, pick, int } from './genBills';
import * as core from './pkg/bookledger_core_wasm.js';

const file = (p) => fileURLToPath(new URL(p, import.meta.url));
beforeAll(() => { core.initSync({ module: readFileSync(file('./pkg/bookledger_core_wasm_bg.wasm')) }); });

/**
 * A made-up period is drawn in paise. The server's answers are written from it in
 * rupees, and the judge works on the paise in BigInt, sharing no code with the
 * page or the core. Its set-off is not a run of steps: IGST credit left after IGST
 * fills four lengths laid end to end, and each head takes what falls on its own.
 */
const HEADS = ['igst', 'cgst', 'sgst', 'cess'];
const over = (a) => (a > 0n ? a : 0n);
const least = (a, b) => (a < b ? a : b);
const add = (xs) => xs.reduce((t, x) => t + x, 0n);
function setOff(tax, credit) {
  const back = credit.map((c) => over(-c)); const below = tax.map((t) => over(-t));
  const owed = tax.map((t, h) => over(t) + back[h]); const have = credit.map(over);
  const [li, lc, ls, lx] = owed; const [ki, kc, ks, kx] = have;
  const spare = over(ki - li);
  const [gc, gs] = [over(lc - kc), over(ls - ks)];
  const falls = (from, length) => least(over(spare - from), length);
  const toC = falls(0n, gc) + falls(gc + gs, lc - gc);
  const toS = falls(gc, gs) + falls(gs + lc, ls - gs);
  const [ownC, ownS] = [least(kc, lc - toC), least(ks, ls - toS)];
  const open = over(li - ki);
  const cToI = least(kc - ownC, open); const sToI = least(ks - ownS, open - cToI);
  const paid = [least(ki, li) + cToI + sToI, toC + ownC, toS + ownS, least(kx, lx)];
  const used = [least(ki, li) + toC + toS, ownC + cToI, ownS + sToI, least(kx, lx)];
  return { owed, have, back, below, paid, used, cash: owed.map((o, h) => o - paid[h]), left: have.map((k, h) => k - used[h]) };
}

const rs = (p) => Number(p) / 100;
const byHead = (v) => Object.fromEntries(HEADS.map((h, n) => [h, rs(v[n])]));
const values = ([taxable, igst, cgst, sgst]) => ({ taxable: rs(taxable), igst: rs(igst), cgst: rs(cgst), sgst: rs(sgst) });
const rowOf = (r, most = 99999999) => Array.from({ length: 4 }, () => pick(r, [0, int(r, 0, 300), int(r, 0, most)]));

function month(r, { reversals = false } = {}) {
  const a = rowOf(r).map((v) => (r() < 0.05 ? -v : v)); const nil = int(r, 0, 999999);
  const gross = rowOf(r); gross[3] = 0;
  const net = gross.map((g, h) => (h === 3 ? 0 : g - pick(r, [0, 0, int(r, 0, g), reversals ? g + int(r, 1, 99999) : 0])));
  const claimless = [...rowOf(r).slice(1), 0];
  const inter = Array.from({ length: int(r, 0, 6) }, () => rowOf(r).slice(0, 2));
  const rets = rowOf(r, 99999); const drift = pick(r, [0, 0, 1, -1, 99, 100, -99, -100, 101, int(r, -9999, 9999)]);
  const books = [a[0] + nil, ...a.slice(1)];
  const bills = books.map((v, n) => v + rets[n] + (r() < 0.4 ? drift : 0));
  const s = setOff([...a.slice(1), 0].map(BigInt), net.map(BigInt));
  const zero = { taxable: 0, igst: 0, cgst: 0, sgst: 0, cess: 0 };
  return {
    s, a, nil, gross, net, claimless, inter, rets, books, bills,
    outward: { section3_1: { a: { ...values(a), cess: 0 }, b: zero, c: { ...zero, taxable: rs(nil) }, d: zero, e: zero }, section3_2: inter.map(([t, i], n) => ({ place_of_supply: `secret ${n}`, taxable: rs(t), igst: rs(i) })), saved_tax_no_rate: { bills: int(r, 0, 2), taxable: 5, igst: 1, cgst: 0, sgst: 0 }, unknown: { rate_not_recorded: { bills: int(r, 0, 2), value: 77.5 } } },
    inward: { itc: byHead(net), itc_before_returns: byHead(gross), ineligible: byHead(claimless) },
    gstr1: { bills: [], totals: values(bills), returns: values(rets) },
    setoff: {
      liability: byHead(s.owed), credit: byHead(s.have), reversal_owed: byHead(s.back), liability_below_zero: byHead(s.below),
      paid_via_itc: byHead(s.paid), itc_used: byHead(s.used), cash: byHead(s.cash), cash_total: rs(add(s.cash)), leftover: byHead(s.left), leftover_total: rs(add(s.left)),
    },
  };
}
const texts = (lines) => JSON.stringify({ ok: true, lines: lines.map((l) => l.map(String)) });
const big = (v) => v.map(BigInt);
function judge3b(m) {
  const { s } = m; const steps = [s.owed, s.paid, s.used, s.cash, s.left];
  const [b, k] = [big(m.bills).map((v, n) => v - BigInt(m.rets[n])), big(m.books)];
  const tie = (x, y) => [x, y, x - y, x - y > -100n && x - y < 100n ? 1n : 0n];
  return texts([
    [k[0], ...k.slice(1), 0n], [add(m.inter.map((i) => BigInt(i[0]))), add(m.inter.map((i) => BigInt(i[1])))],
    ...steps, steps.map(add), big(m.gross).map((g, h) => g - BigInt(m.net[h])), [add(big(m.net)), add(big(m.claimless))],
    ...b.map((v, n) => tie(v, k[n])), tie(add(b.slice(1)), add(k.slice(1))),
  ]);
}
const page3b = (m) => { const gstr3b = buildGSTR3B(m.outward, m.inward, m.setoff); return { gstr3b, tieoutRows: tieoutRowsOf(gstr3b, gstr1FromServer(m.gstr1)), itcLedgerRows: buildItcLedger(gstr3b) }; };
const map3b = (m) => toCoreGstr3b(m.outward, m.inward, m.gstr1, m.setoff);

// ── GSTR-1 ──
const PLACES = ['Kerala', 'KERALA', 'Tamil Nadu', 'Goa', 'secret land', ''];
const RATES = [null, 0, 0.25, 3, 5, 12, 18, 28, 40];
const fours = (rows) => [0, 1, 2, 3].map((n) => add(rows.map((r) => BigInt(r[n]))));
/** `fine`: the amounts kept in 1/100 paise, as a stored total can be; each figure is rounded on its own. */
function sales(r, { fine = false } = {}) {
  const u = fine ? 100n : 1n; const near = (v) => (v + u / 2n) / u;
  const draw = () => (fine ? int(r, 0, 99999999) : int(r, 0, 999999));
  const bills = Array.from({ length: int(r, 0, 30) }, (_, i) => {
    const inter = r() < 0.4;
    const parts = Array.from({ length: int(r, 1, 3) }, () => { const t = draw(); const g = draw(); return inter ? [t, g, 0, 0] : [t, 0, g, g]; });
    const rates = [...RATES].sort(() => r() - 0.5).slice(0, parts.length);
    const at = pick(r, [0, 1, 2, 3, 4, 5]);
    const value = pick(r, [int(r, 1, 99999), 25000000, 25000001, 24999999, int(r, 25000000, 90000000)]);
    return { id: `S${i}`, b2b: r() < 0.3, inter, at, value: BigInt(value) * u, parts: parts.map((p) => p.map((v) => near(BigInt(v)))), rates, sum: fours(parts) };
  });
  const hsn = Array.from({ length: int(r, 0, 12) }, () => rowOf(r, 999999));
  const total = (v) => near(add(v));
  const all = [total(bills.map((b) => b.value)), ...[0, 1, 2, 3].map((n) => total(bills.map((b) => b.sum[n])))];
  return {
    bills: bills.map((b) => ({ ...b, row: [near(b.value), ...b.sum.map(near)] })), hsn, all,
    raw: {
      bills: bills.map((b) => ({ id: b.id, invoice_no: `secret-${b.id}`, party_name: 'secret', gstin: b.b2b ? 'secret' : null, b2b: b.b2b, inter: b.inter, place_of_supply: PLACES[b.at], value: rs(near(b.value)), ...values(b.sum.map(near)), rates: b.parts.map((p, n) => ({ rate: b.rates[n], ...values(p) })) })),
      hsn: hsn.map((h, n) => ({ hsn: `secret ${n}`, rate: 18, qty: 1.5, ...values(h) })),
      totals: { bills: bills.length, value: rs(all[0]), ...values(all.slice(1)) },
    },
  };
}
function judge1({ bills, hsn }) {
  const large = (b) => !b.b2b && b.inter && b.row[0] > 25000000n;
  const table = bills.map((b) => (b.b2b ? 0n : large(b) ? 1n : 2n));
  const sums = (list) => [BigInt(list.length), ...[0, 1, 2, 3, 4].map((n) => add(list.map((b) => b.row[n])))];
  const seen = []; const place = (b) => [0, 0, 1, 2, 3, 4][b.at]; const parts = new Map();
  for (const b of bills) {
    if (!seen.includes(place(b))) seen.push(place(b));
    if (b.b2b || large(b)) continue;
    b.parts.forEach((p, n) => {
      const key = [b.inter ? 1 : 0, b.inter ? seen.indexOf(place(b)) : 0, b.rates[n] === null ? -1 : Math.round(b.rates[n] * 10000)].join();
      parts.set(key, [...(parts.get(key) || []), p]);
    });
  }
  const small = [...parts].map(([key, ps]) => [...key.split(',').map(BigInt), BigInt(ps.length), ...fours(ps)]);
  const foot = (rows) => { const f = fours(rows); return [BigInt(rows.length), ...f, add(f)]; };
  return texts([sums(bills), sums(bills.filter((b) => b.b2b)), sums(bills.filter(large)), foot(small.map((x) => x.slice(4))), foot(hsn), table, hsn.map((h) => add(big(h))), ...small]);
}
const page1 = (s) => { const g = gstr1FromServer(s.raw); return [g, gstr1Totals(g)]; };

function runs(seed, count, make, map, compare, judge, fn) {
  const r = rng(seed); const n = {}; const odd = []; let coreWrong = 0;
  for (let i = 0; i < count; i += 1) {
    const m = make(r); const mapped = map(m); const c = compare(m, mapped);
    const k = c.status === 'different' ? c.cls : c.status;
    n[k] = (n[k] || 0) + 1;
    if (!['same', 'gst-bills-rounded'].includes(k)) { odd.push(c); continue; }
    if (core[fn](JSON.stringify(mapped.input)) !== judge(m)) coreWrong += 1;
  }
  expect(odd.slice(0, 1)).toEqual([]);
  return { ...n, coreWrong };
}
const run3b = (seed, count, o) => runs(seed, count, (r) => month(r, o), map3b, (m, mapped) => compareGstr3b(core, mapped, page3b(m)), judge3b, 'gstr3b');
const run1 = (seed, count, o) => runs(seed, count, (r) => sales(r, o), (s) => toCoreGstr1(s.raw), (s, mapped) => compareGstr1(core, mapped, ...page1(s)), judge1, 'gstr1');

describe('the judge', () => {
  it('gives what migration 20270169 checks of gst_setoff', () => {
    const cases = [
      [[0, 100, 100, 0], [150, 60, 60, 0], [0, 0, 0, 0], [0, 60, 10, 0]], [[0, 100, 100, 0], [100, 100, 0, 0], [0, 0, 0, 0], [0, 0, 0, 0]],
      [[0, 0, 100, 0], [0, 100, 0, 0], [0, 0, 100, 0], [0, 100, 0, 0]], [[100, 10, 10, 0], [0, 60, 70, 0], [0, 0, 0, 0], [0, 0, 10, 0]],
      [[0, 0, 0, 0], [0, 0, 0, 0], [0, 0, 0, 0], [0, 0, 0, 0]], [[10, 10, 10, 5], [100, 100, 100, 100], [0, 0, 0, 0], [70, 100, 100, 95]],
      [[0, 0, 0, 50], [100, 100, 100, 20], [0, 0, 0, 30], [100, 100, 100, 0]], [[0, 50, 50, 0], [0, -20, 10, 0], [0, 70, 40, 0], [0, 0, 0, 0]],
    ];
    for (const [tax, credit, cash, left] of cases) expect(setOff(big(tax), big(credit))).toMatchObject({ cash: big(cash), left: big(left) });
  });
});

describe('GSTR-3B: the Rust core against the report', () => {
  it('20,000 made-up months', () => { expect(run3b(20270301, 20000)).toEqual({ same: 20000, coreWrong: 0 }); }, 120000);
  it('5,000 where more credit can be reversed than was claimed', () => {
    expect(run3b(20270302, 5000, { reversals: true })).toEqual({ same: 5000, coreWrong: 0 });
  }, 120000);
  it('a credit ledger that closes below 0 again (before #607) is unexplained', () => {
    const r = rng(20270306); let seen = 0;
    for (let i = 0; i < 200; i += 1) {
      const m = month(r, { reversals: true }); const p = page3b(m);
      if (!p.itcLedgerRows.some((row) => row.owed > 0)) continue;
      const itcLedgerRows = p.itcLedgerRows.map((row) => ({ ...row, closing: row.opening + row.availed - row.reversed - row.utilised }));
      expect(compareGstr3b(core, map3b(m), { ...p, itcLedgerRows }).cls).toBe('unexplained');
      seen += 1;
    }
    expect(seen).toBeGreaterThan(50);
  });
  it('a wrong figure is not explained away', () => {
    const m = month(rng(5)); const p = page3b(m);
    const off = (n) => p.itcLedgerRows.map((row, i) => (i === n ? { ...row, closing: row.closing + 0.01 } : row));
    expect(compareGstr3b(core, map3b(m), { ...p, itcLedgerRows: off(0) })).toMatchObject({ cls: 'unexplained', fields: ['ledger:igst', 'ledger:all'] });
    expect(compareGstr3b(core, map3b(m), { ...p, tieoutRows: p.tieoutRows.map((row) => ({ ...row, status: 'OTHER' })) }).cls).toBe('unexplained');
  });
  it('a set-off read at another moment, or an amount it cannot take, is skipped with a reason', () => {
    const m = month(rng(6));
    const later = { ...m.outward, section3_1: { ...m.outward.section3_1, a: { ...m.outward.section3_1.a, igst: m.outward.section3_1.a.igst + 1 } } };
    expect(toCoreGstr3b(later, m.inward, m.gstr1, m.setoff)).toEqual({ skip: 'reads-apart' });
    expect(toCoreGstr3b(m.outward, { ...m.inward, ineligible: { igst: 1.005 } }, m.gstr1, m.setoff)).toEqual({ skip: 'amount' });
  });
});

describe('GSTR-1: the Rust core against the report', () => {
  it('10,000 made-up periods', () => { expect(run1(20270303, 10000)).toEqual({ same: 10000, coreWrong: 0 }); }, 120000);
  it('3,000 whose bills hold parts of a paisa', () => {
    const n = run1(20270304, 3000, { fine: true });
    expect(n.coreWrong).toBe(0);
    expect(n['gst-bills-rounded']).toBeGreaterThan(1000);
    expect(n.same + n['gst-bills-rounded']).toBe(3000);
  }, 120000);
  it('a period total moved on the page by a paisa or a rupee is never named rounded', () => {
    const r = rng(20270305); const n = { moved: 0, rounded: 0 };
    for (const fine of [false, true]) {
      for (let i = 0; i < 400; i += 1) {
        const s = sales(r, { fine }); const mapped = toCoreGstr1(s.raw); const [g, t] = page1(s);
        for (const by of [0.01, -0.01, 1, -1]) {
          const k = pick(r, ['invoiceValue', 'taxable', 'igst', 'cgst', 'sgst']);
          const c = compareGstr1(core, mapped, { ...g, totals: { ...g.totals, [k]: g.totals[k] + by } }, t);
          n.moved += 1; if (c.cls === 'gst-bills-rounded') n.rounded += 1;
        }
      }
    }
    expect(n).toEqual({ moved: 3200, rounded: 0 });
  }, 120000);
  it('the server\'s own total far from its bills, or off with one bill, is not named rounded', () => {
    const bill = (i) => ({ id: `S${i}`, b2b: true, inter: false, value: 1, taxable: 1, igst: 0, cgst: 0, sgst: 0, rates: [] });
    const cls = (count, off) => {
      const raw = { bills: Array.from({ length: count }, (_, i) => bill(i)), hsn: [], totals: { bills: count, value: count, taxable: count + off, igst: 0, cgst: 0, sgst: 0 } };
      return compareGstr1(core, toCoreGstr1(raw), ...page1({ raw })).cls;
    };
    expect([cls(600, 0.22), cls(600, 0.49), cls(600, 0.5), cls(600, 1), cls(1, 0.01)])
      .toEqual(['gst-bills-rounded', 'gst-bills-rounded', 'unexplained', 'unexplained', 'unexplained']);
  });
  it('a bill missing from the total, or in the wrong table, is not explained away', () => {
    const r = rng(8); let s = sales(r); while (s.bills.length < 5 || !s.bills.some((b) => b.b2b)) s = sales(r);
    const mapped = toCoreGstr1(s.raw); const [g, t] = page1(s);
    expect(compareGstr1(core, mapped, { ...g, totals: { ...g.totals, taxable: g.totals.taxable + 50 } }, t)).toMatchObject({ cls: 'unexplained', fields: ['all:taxable'] });
    const moved = { ...g, b2b: g.b2b.slice(1) };
    expect(compareGstr1(core, mapped, moved, gstr1Totals(moved)).cls).toBe('unexplained');
  });
});

describe('the switch', () => {
  const memory = (init = {}) => { const m = new Map(Object.entries(init)); return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) }; };
  let warn;
  beforeEach(() => { __resetShadowForTests(); warn = vi.spyOn(console, 'warn').mockImplementation(() => {}); });
  afterEach(() => warn.mockRestore());
  it('the core is not loaded when off; counted when on; nothing personal kept; bad input never throws', async () => {
    const load = vi.fn(() => core); const on = memory({ [FLAG_KEY]: '1' });
    const m = month(rng(9)); const s = sales(rng(10)); const [g, t] = page1(s);
    const ask3b = (who, storage, extra) => shadowGstr3b(who, m.outward, m.inward, m.gstr1, m.setoff, { ...page3b(m), ...extra }, { storage, loadCore: load });
    const ask1 = (who, storage, totals = t) => shadowGstr1(who, s.raw, g, totals, { storage, loadCore: load });
    for (const ask of [ask3b, ask1]) {
      expect(await ask('another-shop', on)).toEqual({ status: 'off' });
      expect(await ask(DEMO_TENANT_ID, memory())).toEqual({ status: 'off' });
    }
    expect(load).not.toHaveBeenCalled();
    expect([(await ask3b(DEMO_TENANT_ID, on)).status, (await ask1(DEMO_TENANT_ID, on)).status]).toEqual(['same', 'same']);
    await ask3b(DEMO_TENANT_ID, on, { tieoutRows: [] });
    await ask1(DEMO_TENANT_ID, on, { ...t, hsn: { ...t.hsn, taxable: t.hsn.taxable + 1 } });
    expect(shadowStats(on).where).toMatchObject({ 'gstr-3b': { compared: 2, same: 1, different: 1 }, 'gstr-1': { compared: 2, same: 1, different: 1 } });
    expect(JSON.stringify(shadowDifferences(on))).not.toMatch(/secret|"S\d/);
    await expect(shadowGstr3b(DEMO_TENANT_ID, null, null, null, null, null, { storage: on, loadCore: load })).resolves.toBeTruthy();
    await expect(shadowGstr1(DEMO_TENANT_ID, null, null, null, { storage: on, loadCore: load })).resolves.toBeTruthy();
  });
  it('each report asks once its reads are in, and never waits for it', () => {
    const src = (f) => readFileSync(file(`../../components/reports/${f}.jsx`), 'utf8');
    expect(src('GSTR3BReport')).toContain('if (returnRead) shadowGstr3b(');
    expect(src('GSTR1Report')).toContain('if (returnRead) shadowGstr1(');
  });
});
