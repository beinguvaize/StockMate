import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll, vi } from 'vitest';
import { clientFacts, clientRows } from '../clientView';
import { ageCreditBills, bySupplierName } from '../../components/reports/apAgingFigures';
import { toCoreClientAgeing, compareClientAgeing, shadowClientAgeing, toCoreSupplierAgeing, compareSupplierAgeing, shadowSupplierAgeing } from './ageingShadow';
import { shadowStats, shadowDifferences, FLAG_KEY, DEMO_TENANT_ID, __resetShadowForTests } from './shadow';
import { rng, pick, int } from './genBills';
import * as core from './pkg/bookledger_core_wasm.js';

const file = (p) => fileURLToPath(new URL(p, import.meta.url));
beforeAll(() => { core.initSync({ module: readFileSync(file('./pkg/bookledger_core_wasm_bg.wasm')) }); });

/**
 * The Clients list and supplier ageing. A made-up shop is drawn from the AGE of
 * each bill and what is still owed on it; dates and paid amounts are written
 * from those. The judge knows only the ages and the amounts, in fractions, and
 * shares no code with the pages or the core.
 */
const EDGES = [0, 1, 29, 30, 31, 59, 60, 61, 89, 90, 91, 119, 120, 121, 149, 150, 151, 365, 1461];
const clock = (r) => new Date(int(r, 2020, 2032), int(r, 0, 11), int(r, 1, 28), int(r, 0, 23), int(r, 0, 59));
const iso = (now, age) => { const d = new Date(now.getFullYear(), now.getMonth(), now.getDate() - age, 12); return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(d.getDate()).padStart(2, '0')}`; };
const ageOf = (r) => pick(r, [pick(r, EDGES), int(r, 0, 400), -int(r, 1, 40)]);
const paisa = (n4) => (n4 + 50n) / 100n;
const row = (ts) => {
  const o = Array(9).fill(0n);
  for (const t of ts) { const p = paisa(BigInt(t.e4)); o[0] += p; o[1 + [30, 60, 90, 120, 150].filter((x) => t.age > x).length] += p; o[7] += 1n; if (t.age > o[8]) o[8] = BigInt(t.age); }
  return o;
};

function clientShop(r, { times = false, fine = false } = {}) {
  const now = clock(r); const people = int(r, 1, 10); const truth = []; const sales = [];
  for (let i = int(r, 0, 30); i > 0; i -= 1) {
    const age = ageOf(r); const who = int(r, 0, people - 1); const total = int(r, 1, 999999); const owes = pick(r, [total, 0, int(r, 0, total)]);
    const dead = r() < 0.1; const at = iso(now, age);
    // half a paisa more to pay, and so still owed
    const half = fine && owes && r() < 0.3 ? 50 : 0;
    if (owes && !dead) truth.push({ who, age, e4: owes * 100 + half });
    sales.push({ id: `S${i}`, shopId: `C${who}`, customer: 'secret', date: times && r() < 0.3 ? `${at}T${String(int(r, 0, 23)).padStart(2, '0')}:30:00` : at, totalAmount: (total * 100 + half) / 10000, paidAmount: (total - owes) / 100, paymentStatus: dead ? 'VOIDED' : owes ? 'PARTIAL' : 'PAID', ...(dead && { voided_at: 'x', status: 'VOIDED' }) });
  }
  sales.push({ id: 'walk-in', shopId: null, date: iso(now, 50), totalAmount: 5, paidAmount: 0 });
  const billed = (w) => Math.round(truth.filter((t) => t.who === w).reduce((s, t) => s + t.e4 / 100, 0));
  // Mostly the bills' own sum; else less (an advance), more (an old balance), or nothing much.
  const owed = Array.from({ length: people }, (_, w) => pick(r, [billed(w), billed(w), int(r, -99999, 9999999), int(r, 0, 120)]));
  return { now: +now, truth, sales, owed, clients: owed.map((o, w) => ({ id: `C${w}`, name: `secret ${w}`, outstanding_balance: o / 100 })) };
}
const judgeClients = ({ truth, owed }) => owed.map((o, w) => {
  const c = row(truth.filter((t) => t.who === w)); const late = c[0] - c[1]; const b = BigInt(o);
  return [...c, o <= 50 || !c[0] ? 0n : (2n * b * late + c[0]) / (2n * c[0])].map(String); // nearest, a half up
});

function supplierShop(r, { fine = false, crumbs = false } = {}) {
  const now = clock(r); const people = int(r, 1, 8); const truth = []; const purchases = [];
  for (let i = int(r, 1, 30); i > 0; i -= 1) {
    const age = ageOf(r); const who = int(r, 0, people - 1); const total = int(r, 2, 999999) * 100;
    const owes = crumbs && r() < 0.2 ? 100 : fine && r() < 0.3 ? total - 50 : pick(r, [total, 0, int(r, 2, total / 100) * 100]);
    const credit = r() < 0.85;
    if (credit && owes > 100) truth.push({ who, age, e4: owes });
    purchases.push({ id: `PUR-${i}`, supplier_id: who % 3 ? `V${who}` : null, supplier_name: `secret ${who}`, payment_type: credit ? pick(r, ['Credit', 'CREDIT', 'credit']) : 'CASH', date: iso(now, age), total_amount: total / 10000, paid_amount: (total - owes) / 10000 });
  }
  return { now: +now, truth, purchases, suppliers: Array.from({ length: people }, (_, w) => ({ id: `V${w}`, name: `secret ${w}`, balance: 5 })) };
}

const clientPage = (s) => clientRows(s.clients, clientFacts(s.clients, s.sales, [], s.now), s.now);
function supplierPage(s) { const a = ageCreditBills(s.purchases, s.suppliers, new Date(s.now)); return [a, bySupplierName(a.rows)]; }

function runs(count, one) {
  const n = {}; const odd = []; const coreWrong = [];
  for (let i = 0; i < count; i += 1) {
    const { c, mapped, want } = one();
    const k = c.status === 'different' ? c.cls : c.status === 'skipped' ? c.reason : c.status;
    n[k] = (n[k] || 0) + 1;
    if (k === 'unexplained' || k === 'core-error') odd.push({ c, mapped });
    if (!mapped.input) continue;
    const got = JSON.parse(core.receivable_ageing(JSON.stringify(mapped.input)));
    if (JSON.stringify(got.customers) !== JSON.stringify(want(mapped))) coreWrong.push({ got, want: want(mapped) });
  }
  expect(coreWrong.slice(0, 1)).toEqual([]);
  expect(odd.slice(0, 1)).toEqual([]);
  return n;
}
const clients = (seed, count, opts) => { const r = rng(seed); return runs(count, () => {
  const s = clientShop(r, opts); const rows = clientPage(s).sort((a, b) => a.id.localeCompare(b.id)); const mapped = toCoreClientAgeing(s.sales, rows, s.now);
  return { c: compareClientAgeing(core, mapped, rows), mapped, want: () => judgeClients(s) };
}); };
const suppliers = (seed, count, opts) => { const r = rng(seed); return runs(count, () => {
  const s = supplierShop(r, opts); const mapped = toCoreSupplierAgeing(s.purchases, s.suppliers, s.now);
  return { c: compareSupplierAgeing(core, mapped, ...supplierPage(s)), mapped, want: (m) => m.who.map((name) => [...row(s.truth.filter((t) => `secret ${t.who}` === name)), 0n].map(String)) };
}); };

describe('the Clients list: the Rust core against the page', () => {
  it('20,000 made-up shops', () => { expect(clients(20270301, 20000)).toEqual({ same: 20000 }); }, 120000);
  it('3,000 with bills dated with a time', () => { expect(clients(20270302, 3000, { times: true })).toEqual({ same: 1957, 'ageing-part-day': 1043 }); }, 120000);
  it('an overdue part of exactly half a paisa, which the page rounds down', () => {
    const now = +new Date(2026, 11, 24, 9); const bill = (date, p) => ({ shopId: 'C1', date, totalAmount: p / 100, paidAmount: 0 });
    const s = { now, sales: [bill('2026-12-20', 2685), bill('2026-11-10', 2463)], clients: [{ id: 'C1', outstanding_balance: 77.22 }] }; const rows = clientPage(s);
    expect(compareClientAgeing(core, toCoreClientAgeing(s.sales, rows, now), rows)).toEqual({ status: 'different', fields: ['customer:0:overdue'], web: { 'customer:0:overdue': 3694 }, core: { 'customer:0:overdue': 3695 }, cls: 'ageing-half-paisa' });
  });
});
describe('the Clients list with half a paisa unpaid on a bill', () => {
  it('3,000 made-up shops: the page adds first and rounds once, the core rounds each bill', () => { expect(clients(20270306, 3000, { fine: true })).toEqual({ same: 1413, 'ageing-half-paisa-total': 1587 }); }, 120000);
  it('one bill is a paisa low on the page; a wrong band beside it is not explained away', () => {
    const now = +new Date(2026, 11, 24, 9); const s = { sales: [{ shopId: 'C1', date: '2026-12-20', totalAmount: 1.005, paidAmount: 0 }], clients: [{ id: 'C1', outstanding_balance: 1 }] };
    const rows = clientRows(s.clients, clientFacts(s.clients, s.sales, [], now), now); const mapped = toCoreClientAgeing(s.sales, rows, now);
    expect(compareClientAgeing(core, mapped, rows)).toEqual({ status: 'different', fields: ['customer:0:d0to30'], web: { 'customer:0:d0to30': 100 }, core: { 'customer:0:d0to30': 101 }, cls: 'ageing-half-paisa-total' });
    const wrong = [{ ...rows[0], _facts: { ...rows[0]._facts, aging: { ...rows[0]._facts.aging, d0to30: 0.99 } } }];
    expect(compareClientAgeing(core, mapped, wrong).cls).toBe('unexplained');
  });
});
describe('supplier ageing: the Rust core against the report', () => {
  it('20,000 made-up shops', () => { expect(suppliers(20270303, 20000)).toEqual({ same: 19476, 'no-bills': 524 }); }, 120000);
  it('3,000 with half a paisa unpaid', () => { expect(suppliers(20270304, 3000, { fine: true })).toEqual({ same: 1961, 'ageing-half-paisa': 986, 'no-bills': 53 }); }, 120000);
  it('3,000 with one paisa left on a bill', () => { expect(suppliers(20270305, 3000, { crumbs: true })).toEqual({ same: 785, 'ageing-one-paisa': 2152, 'no-bills': 63 }); }, 120000);
});

describe('suppliers with one name', () => {
  it('are two rows for the core too, and a bill that does not say which is a third', () => {
    const now = +new Date(2026, 11, 24, 9); const buy = (id, who, rupees) => ({ id, supplier_id: who, supplier_name: 'secret', payment_type: 'Credit', date: '2026-11-03', total_amount: rupees, paid_amount: 0 });
    const s = { now, suppliers: [{ id: 'A', name: 'secret' }, { id: 'B', name: 'secret' }], purchases: [buy('1', 'A', 100), buy('2', 'B', 40), buy('3', null, 7)] };
    const mapped = toCoreSupplierAgeing(s.purchases, s.suppliers, now);
    expect(mapped.input.customers).toBe(3);
    expect(compareSupplierAgeing(core, mapped, ...supplierPage(s))).toEqual({ status: 'same', fields: [] });
  });
});

describe('what the core is given', () => {
  const now = +new Date(2026, 11, 24, 9);
  const sale = { shopId: 'C1', date: '2026-11-03', totalAmount: 10.5, paidAmount: 4 };
  const client = [{ id: 'C1', name: 'secret', outstanding_balance: 6.5 }];
  const buy = { id: 'p', supplier_name: 'secret', payment_type: 'Credit', date: '2026-11-03', total_amount: 10.5, paid_amount: 4 };
  it('numbers and days only', () => {
    expect(toCoreClientAgeing([sale], client, now).input).toEqual({ today: 20261224, customers: 1, bills: [[20261103, 0, 65000]], owed: [650] });
    expect(toCoreSupplierAgeing([buy], [], now).input).toEqual({ today: 20261224, customers: 1, bills: [[20261103, 0, 65000]] });
  });
  it('what it cannot take is skipped with a reason', () => {
    expect([
      toCoreClientAgeing([{ ...sale, date: null }], client, now).skip, toCoreClientAgeing([{ ...sale, totalAmount: 1.23456 }], client, now).skip, toCoreClientAgeing([sale], [{ id: 'C1', outstanding_balance: 1.234 }], now).skip,
      toCoreSupplierAgeing([{ ...buy, date: null }], [], now).skip, toCoreSupplierAgeing([{ ...buy, paid_amount: 1.23456 }], [], now).skip, toCoreSupplierAgeing([{ ...buy, paid_amount: 10.5 }], [], now).skip,
    ]).toEqual(['date', 'amount', 'amount', 'date', 'amount', 'no-bills']);
  });
  it('a wrong figure on a page is not explained away', () => {
    const s = { now, sales: [sale], clients: client }; const rows = clientPage(s);
    expect(compareClientAgeing(core, toCoreClientAgeing([sale], rows, now), rows).status).toBe('same');
    expect(compareClientAgeing(core, toCoreClientAgeing([sale], rows, now), [{ ...rows[0], _overdue: 7 }])).toMatchObject({ cls: 'unexplained', fields: ['customer:0:overdue'] });
    const [a, table] = supplierPage({ now, purchases: [buy], suppliers: [] });
    expect(compareSupplierAgeing(core, toCoreSupplierAgeing([buy], [], now), a, table).status).toBe('same');
    expect(compareSupplierAgeing(core, toCoreSupplierAgeing([buy], [], now), { ...a, total: 7 }, table)).toMatchObject({ cls: 'unexplained', fields: ['total'] });
  });
});

describe('the switch', () => {
  const memory = (init = {}) => { const m = new Map(Object.entries(init)); return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) }; };
  it('the core is not loaded when off; counted under its page when on; nothing personal kept; bad input never throws', async () => {
    __resetShadowForTests(); const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    const load = vi.fn(() => core); const on = memory({ [FLAG_KEY]: '1' }); const r = rng(5);
    const c = clientShop(r); const rows = clientPage(c); const s = supplierShop(r); const [a, table] = supplierPage(s);
    const ask = (t, storage, list = rows, aging = a) => Promise.all([
      shadowClientAgeing(t, c.sales, list, { storage, loadCore: load, now: c.now }), shadowSupplierAgeing(t, s.purchases, s.suppliers, aging, table, { storage, loadCore: load, now: s.now })]);
    expect([...await ask('another-shop', on), ...await ask(DEMO_TENANT_ID, memory())]).toEqual(Array(4).fill({ status: 'off' }));
    expect(load).not.toHaveBeenCalled();
    expect((await ask(DEMO_TENANT_ID, on)).map((x) => x.status)).toEqual(['same', 'same']);
    await ask(DEMO_TENANT_ID, on, rows.map((x) => ({ ...x, _overdue: 1e6 })), { ...a, total: 1 });
    for (const w of ['client-ageing', 'supplier-ageing']) expect(shadowStats(on).where[w]).toMatchObject({ compared: 2, same: 1, different: 1 });
    expect(JSON.stringify(shadowDifferences(on))).not.toMatch(/secret|PUR-|"[SCV]\d/);
    await expect(shadowClientAgeing(DEMO_TENANT_ID, null, null, { storage: on, loadCore: load })).resolves.toBeTruthy();
    await expect(shadowSupplierAgeing(DEMO_TENANT_ID, null, null, null, null, { storage: on, loadCore: load })).resolves.toBeTruthy();
    warn.mockRestore();
  });
  it('the pages ask it once everything is read, and never wait for it', () => {
    const page = readFileSync(file('../../pages/Clients.jsx'), 'utf8');
    expect(page).toContain('const agingRead = !loading && !peopleError && !salesLoading && !salesError;');
    expect(page).toContain('if (agingRead) shadowClientAgeing(');
    const report = readFileSync(file('../../components/reports/APAgingReport.jsx'), 'utf8');
    expect(report).toContain('const agingRead = !loading && !rdErr1 && !rdErr2;');
    expect(report).toContain('if (agingRead) shadowSupplierAgeing(');
  });
});
