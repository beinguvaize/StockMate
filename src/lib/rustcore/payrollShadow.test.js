/**
 * A pay run: the web's rule (lib/payRun, which the payroll-run function runs)
 * against the Rust core, and both against exact fractions worked out here from
 * the staff and their marks, sharing no code with either.
 */
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll, beforeEach, vi } from 'vitest';
import { buildPayRun } from '../payRun';
import { coveredForWindow } from '../payrollPeriods';
import * as statutory from '../statutory';
import { toCorePayRun, comparePayRun, shadowPayRun } from './payrollShadow';
import { shadowStats, FLAG_KEY, DEMO_TENANT_ID, __resetShadowForTests } from './shadow';
import { rng, pick, int } from './genBills';
import * as core from './pkg/bookledger_core_wasm.js';

const file = (p) => fileURLToPath(new URL(p, import.meta.url));
beforeAll(() => { core.initSync({ module: readFileSync(file('./pkg/bookledger_core_wasm_bg.wasm')) }); });

// ── Made-up staff, marks and earlier runs ──────────────────────────────────
const day = (n) => new Date(Date.UTC(2026, 0, 1 + n)).toISOString().slice(0, 10);
const numOf = (iso) => Math.round((Date.parse(iso) - Date.UTC(2026, 0, 1)) / 86400000);
const monthLength = (iso) => new Date(Date.UTC(+iso.slice(0, 4), +iso.slice(5, 7), 0)).getUTCDate();
const STATES = [null, null, ...statutory.PT_STATES.map((s) => s.key), 'Tamil Nadu', 'Nowhere'];
const MARKS = ['PRESENT', 'HALF_DAY', 'LEAVE', 'SICK', 'ABSENT', 'OT'];

function genRun(r) {
  const start = int(r, 0, 330);
  const month = r() < 0.5;
  const from = month ? `${day(start).slice(0, 7)}-01` : day(start);
  const to = month ? `${from.slice(0, 7)}-${String(monthLength(from)).padStart(2, '0')}` : day(start + pick(r, [0, 3, 6, 6, 13, 40]));
  const employees = Array.from({ length: int(r, 1, 5) }, (_, i) => ({
    id: `e${i}`, name: 'x', status: pick(r, ['ACTIVE', 'ACTIVE', 'ACTIVE', 'ON_LEAVE']),
    pay_type: pick(r, ['MONTHLY', 'MONTHLY', 'WEEKLY', 'DAILY', 'DAILY']),
    salary: pick(r, [int(r, 10, 600) * 100, int(r, 10, 120) * 500, int(r, 1000, 60000), int(r, 100000, 6000000) / 100, 15000, 21000]),
    daily_rate: pick(r, [int(r, 3, 30) * 50, int(r, 300, 1500), int(r, 30000, 150000) / 100]),
    epf_enabled: r() < 0.5, epf_on_full_wage: r() < 0.3, esi_enabled: r() < 0.5,
    professional_tax_state: pick(r, STATES), tds_monthly: pick(r, [0, 0, 0, 500, 1234.5, null]),
  }));
  const attendance = {};
  for (const e of employees) {
    attendance[e.id] = {};
    const many = r() < 0.4 ? 0.1 : 0.8;
    for (let n = numOf(from) - 3; n <= numOf(to) + 3; n += 1) {
      if (r() < many) attendance[e.id][day(n)] = { status: pick(r, MARKS), custom_rate: r() < 0.1 ? int(r, 300, 90000) / 100 : null };
    }
  }
  const adjustments = Object.fromEntries(employees.filter(() => r() < 0.3).map((e) => [e.id, {
    overtime: pick(r, [0, int(r, 1, 900), int(r, 1, 90000) / 100]), commission: pick(r, [0, int(r, 1, 90000) / 100]),
    bonus: pick(r, [0, 500, 250.5]), deductions: pick(r, [0, 100, int(r, 1, 50000) / 100]),
  }]));
  const records = [];
  if (r() < 0.4) { // an earlier run over some of the same days
    const a = int(r, numOf(from) - 3, numOf(to)); const b = Math.min(a + int(r, 0, 12), numOf(to));
    const old = buildPayRun({ employees, attendance, records: [], from: day(a), to: day(b) });
    const items = old.items.map((i) => (r() < 0.3 ? { ...i, statutoryLines: undefined } : i)); // an old one: only the sum
    records.push({ id: 'p', period: `${day(a)}/${day(b)}`, items, processed_at: `${day(b)}T12:00:00Z` });
  }
  return { employees, attendance, records, adjustments, from, to, includeOnLeave: r() < 0.5 ? ['e0'] : [] };
}

// ── The judge ──────────────────────────────────────────────────────────────
const big = (v, dp) => { const [i, f = ''] = String(Number(v) || 0).split('.'); return BigInt(i + f.padEnd(dp, '0').slice(0, dp)); };
const near = (n, d) => (n < 0n ? -((-n * 2n + d) / (2n * d)) : (n * 2n + d) / (2n * d));
const min = (a, b) => (a < b ? a : b);
function judge(e, { attendance, records, adjustments, from, to }) {
  const marks = Object.entries(attendance[e.id]).filter(([d]) => d >= from && d <= to).map(([, m]) => m);
  let base; let lost = 0n;
  if (e.pay_type === 'DAILY') {
    const halves = marks.reduce((t, m) => t + BigInt({ PRESENT: 2, OT: 2, HALF_DAY: 1 }[m.status] || 0) * big(m.custom_rate ?? e.daily_rate, 2), 0n);
    base = near(halves, 200n);
  } else {
    const off = BigInt(marks.reduce((t, m) => t + ({ ABSENT: 2, HALF_DAY: 1 }[m.status] || 0), 0));
    const all = BigInt(numOf(to) - numOf(from) + 1) * 2n;
    const per = BigInt(e.pay_type === 'WEEKLY' ? 7 : monthLength(to)) * 200n;
    base = near(big(e.salary, 2) * (all > off ? all - off : 0n), per);
    lost = min(near(big(e.salary, 2) * off, per), near(big(e.salary, 2) * all, per));
  }
  // Rates as written in statutory.js: 12% of at most 15,000, 0.75% up to 21,000, slabs.
  const pf = e.epf_enabled ? near((e.epf_on_full_wage ? base : min(base, big(statutory.EPF_WAGE_CEILING, 0))) * big(statutory.EPF_EMPLOYEE_RATE, 6), 1000000n) : 0n;
  const esi = e.esi_enabled && base <= BigInt(statutory.ESI_WAGE_LIMIT) ? (base * big(statutory.ESI_EMPLOYEE_RATE, 6) + 999999n) / 1000000n : 0n;
  const table = statutory.PT_TABLES[String(e.professional_tax_state).toUpperCase().replace(' ', '_')];
  let tax = 0n;
  if (table?.slabs && base > 0n) {
    const months = { MONTHLY: 1n, HALF_YEARLY: 6n, ANNUAL: 12n }[table.basis];
    const charge = BigInt(table.slabs.find(([upTo]) => upTo === Infinity || base * months <= BigInt(upTo))[1]);
    tax = near(min(charge * 12n, BigInt(statutory.PT_ANNUAL_CAP) * months), months * 12n);
  }
  const before = coveredForWindow({ from, to, employeeId: e.id, records }); // given
  const labels = ['Provident fund', 'ESI', 'Professional tax', 'TDS'];
  const due = [pf, esi, tax, near(big(e.tds_monthly, 2), 100n)].map((v, i) => v - min(v, BigInt(before.statutory[labels[i]] || 0)));
  const pool = due.reduce((a, b) => a + b, 0n); const rest = min(pool, BigInt(before.statutory['*'] || 0));
  if (rest > 0n) {
    const parts = due.map((v, i) => ({ i, whole: (rest * v) / pool, over: (rest * v) % pool }));
    const odd = Number(rest - parts.reduce((t, p) => t + p.whole, 0n));
    [...parts].sort((a, b) => (b.over > a.over ? 1 : b.over < a.over ? -1 : a.i - b.i)).slice(0, odd).forEach((p) => { p.whole += 1n; });
    parts.forEach((p) => { due[p.i] -= p.whole; });
  }
  const adj = adjustments[e.id] || {};
  const extras = big(adj.overtime, 2) + big(adj.commission, 2) + big(adj.bonus, 2) - big(adj.deductions, 2);
  const net = near((base - BigInt(before.base) - due.reduce((a, b) => a + b, 0n)) * 100n + extras, 100n);
  return [base, lost, ...due, net > 0n ? net : 0n].map((v) => Number(v) * 100);
}

const FIELDS = ['base', 'lost', 'pf', 'esi', 'tax', 'tds', 'net'];

/** Runs through web, core and judge: outcomes, and how often each was not what the judge says. */
function tally(count, seed, make) {
  const r = rng(seed); const n = {}; const coreWrong = []; const odd = []; let people = 0; let webWrong = 0;
  for (let i = 0; i < count; i += 1) {
    const input = make(r);
    const run = buildPayRun(input);
    const c = comparePayRun(core, toCorePayRun(run, input), run);
    const k = c.status === 'different' ? c.cls : c.reason || c.status;
    n[k] = (n[k] || 0) + 1;
    if (!c.core || k === 'unexplained') { odd.push({ input, c }); continue; }
    [...run.items, ...run.held].forEach((item, l) => {
      people += 1;
      const want = judge(input.employees.find((e) => e.id === item.employeeId), input);
      if (FIELDS.some((f, x) => c.core[`line:${l}:${f}`] !== want[x])) coreWrong.push({ input, item, want });
      if (FIELDS.some((f, x) => c.web[`line:${l}:${f}`] !== want[x])) webWrong += 1;
    });
  }
  expect(coreWrong.slice(0, 1)).toEqual([]);
  expect(odd.slice(0, 1)).toEqual([]);
  return { ...n, people, webWrong };
}

describe('a pay run: the Rust core against the web, and both against exact fractions', () => {
  it('20,000 made-up runs', () => {
    expect(tally(20000, 20261224, genRun)).toEqual({ same: 19989, 'pay-half-rupee': 11, people: 60025, webWrong: 11 });
  }, 120000);

  // The web is a rupee low where the exact pay ends in 50 paise and the binary sum is a hair under.
  it('5,000 made-up runs of whole-hundred salaries in a 28-day month, where 50 paise is common', () => {
    expect(tally(5000, 20261225, (r) => {
      const input = genRun(r);
      return { ...input, from: '2026-02-01', to: '2026-02-28', records: [],
        employees: input.employees.map((e) => ({ ...e, status: 'ACTIVE', pay_type: 'MONTHLY', salary: int(r, 10, 600) * 100 })),
        attendance: Object.fromEntries(input.employees.map((e) => [e.id, Object.fromEntries(Array.from({ length: 28 }, (_, d) => [day(31 + d), { status: pick(r, MARKS) }]))])) };
    })).toEqual({ same: 4977, 'pay-half-rupee': 23, people: 14917, webWrong: 23 });
  }, 120000);
});

/** An earlier run of a few days saved with only the sum of its deductions, everybody with several. */
const onlySums = (r) => {
  const input = genRun(r); const from = '2026-04-01'; const to = '2026-04-30';
  const employees = input.employees.map((e) => ({ ...e, status: 'ACTIVE', pay_type: 'MONTHLY', salary: int(r, 20, 300) * 100, epf_enabled: true, esi_enabled: true, tds_monthly: int(r, 1, 300) }));
  const old = buildPayRun({ employees, attendance: {}, records: [], from, to: day(numOf(from) + int(r, 0, 20)) });
  const items = old.items.map((i) => ({ ...i, statutoryLines: undefined, statutoryTotal: int(r, 1, 400) }));
  return { ...input, employees, attendance: Object.fromEntries(employees.map((e) => [e.id, {}])), from, to, records: [{ id: 'p', period: `${old.from}/${old.to}`, items, processed_at: `${old.to}T12:00:00Z` }] };
};

describe('an earlier run saved with only a deduction total', () => {
  it('20,000 made-up runs: a tie for the last rupee has its own name', () => {
    expect(tally(20000, 20261226, onlySums)).toEqual({ same: 19940, 'pay-deduction-tie': 58, 'pay-half-rupee': 2, people: 59897, webWrong: 60 });
  }, 120000);

  it('a rupee on another line is a tie only when it is one', () => {
    const r = rng(20261226); let i; let run; let c; let tries = 0;
    do { i = onlySums(r); run = buildPayRun(i); c = comparePayRun(core, toCorePayRun(run, i), run); } while (c.cls !== 'pay-deduction-tie' && (tries += 1) < 20000);
    expect(c.cls).toBe('pay-deduction-tie');
    expect(c.fields.every((f) => /:(pf|esi|tax|tds)$/.test(f))).toBe(true);
    const at = Number(c.fields[0].split(':')[1]);
    const moved = (n) => ({ ...run, items: run.items.map((x, k) => (k === at ? { ...x, statutoryLines: x.statutoryLines.map((l, j) => ({ ...l, amount: l.amount + (j === 0 ? n : j === 1 ? -n : 0) })) } : x)) });
    for (const n of [5, -5]) expect(comparePayRun(core, toCorePayRun(run, i), moved(n)).cls).toBe('unexplained');
  });

  it('a claim is in whole rupees: one paisa moved between two deductions is never a tie', () => {
    const r = rng(20261227); const named = {}; let moves = 0;
    for (let n = 0; n < 300; n += 1) {
      const i = onlySums(r); const run = buildPayRun(i); const mapped = toCorePayRun(run, i);
      run.items.forEach((x, k) => x.statutoryLines.forEach((_, a) => x.statutoryLines.forEach((__, b) => {
        if (a === b) return;
        const lines = x.statutoryLines.map((l, j) => ({ ...l, amount: l.amount + (j === a ? -0.01 : j === b ? 0.01 : 0) }));
        const { cls } = comparePayRun(core, mapped, { ...run, items: run.items.map((y, m) => (m === k ? { ...y, statutoryLines: lines } : y)) });
        named[cls] = (named[cls] || 0) + 1; moves += 1;
      })));
    }
    expect(moves).toBeGreaterThan(1000);
    expect(named).toEqual({ unexplained: moves });
  }, 60000);
});

describe('what the core is told', () => {
  const emp = { id: 'a', name: 'A Person', status: 'ACTIVE', pay_type: 'MONTHLY', salary: 15000, epf_enabled: true, esi_enabled: true, professional_tax_state: 'Kerala' };
  const input = (e = {}, more = {}) => ({ employees: [{ ...emp, ...e }], attendance: {}, records: [], from: '2026-11-01', to: '2026-11-30', ...more });
  const mapped = (i) => toCorePayRun(buildPayRun(i), i);

  it('numbers only, with the rates and slabs of statutory.js', () => {
    const { run } = mapped(input());
    expect(run.rates).toEqual([120000, 1500000, 7500, 2100000, 250000]);
    expect(run.lines[0]).toMatchObject({ salary: [1500000, 30, 30, 0], wages_e4: [], takes: [1, 1, 0], before: [0, 0, 0, 0, 0, 0], extras: 0 });
    expect(run.lines[0].slabs.slice(0, 5)).toEqual([6, 1199900, 0, 1799900, 12000]);
    expect(run.lines[0].slabs.slice(-2)).toEqual([1e11, 125000]);
    expect(JSON.stringify(run)).not.toContain('Person');
  });

  it('a changed rate reaches the core from statutory.js alone', () => {
    const src = readFileSync(file('./payrollShadow.js'), 'utf8') + readFileSync(file('../../../desktop-rs/core/src/payroll.rs'), 'utf8').split('#[cfg(test)]')[0];
    for (const rate of ['0.12', '0.0075', '15000', '15_000', '21000', '21_000', '2500', '2_500']) expect(src).not.toContain(rate);
  });

  it('no table for the state: no slabs', () => {
    for (const state of ['Delhi', 'Nowhere', null]) expect(mapped(input({ professional_tax_state: state })).run.lines[0].slabs).toEqual([]);
  });

  it('skips, with the reason, what it cannot take or does not know', () => {
    expect(mapped(input({}, { records: null }))).toEqual({ skip: 'earlier-runs' });
    const paid = { id: 'p', period: '2026-11', items: [{ employeeId: 'a', payType: 'MONTHLY', basePay: 5000, netPay: 5000 }] };
    const i = input({}, { records: [paid] });
    expect(toCorePayRun(buildPayRun(i), i).run.lines[0].before[0]).toBe(500000);
    expect(toCorePayRun(buildPayRun(i), { ...i, records: [] })).toEqual({ skip: 'earlier-runs' });
    expect(toCorePayRun(buildPayRun(i), { ...i, employees: [] })).toEqual({ skip: 'employee' });
    expect(mapped(input({ salary: 15000.123 }))).toEqual({ skip: 'pay' });
    expect(mapped(input({}, { adjustments: { a: { bonus: 1.001 } } }))).toEqual({ skip: 'amount' });
    expect(toCorePayRun({ items: [], held: [] }, input())).toEqual({ skip: 'empty' });
  });

  it('a wrong figure is never explained away', () => {
    const i = input({ salary: 7500 }, { from: '2026-02-01', to: '2026-02-28', attendance: { a: Object.fromEntries(Array.from({ length: 25 }, (_, d) => [day(31 + d), { status: d ? 'ABSENT' : 'HALF_DAY' }])) } });
    const run = buildPayRun(i); const m = toCorePayRun(run, i);
    const cls = (over, totals = {}) => comparePayRun(core, m, { ...run, ...totals, items: [{ ...run.items[0], ...over }] }).cls;
    expect(run.items[0].basePay).toBe(937); // 937.50 exactly
    expect(cls({})).toBe('pay-half-rupee');
    expect(cls({ basePay: 936 }, { totalBase: 936 })).toBe('unexplained');
    expect(cls({ basePay: 939 }, { totalBase: 939 })).toBe('unexplained');
    expect(cls({ netPay: run.items[0].netPay + 1 }, { totalNet: run.totalNet + 1 })).toBe('unexplained');
    expect(cls({ statutoryLines: [] })).toBe('unexplained');
    expect(cls({}, { totalNet: run.totalNet + 1 })).toBe('unexplained');
  });
});

describe('the switch', () => {
  const kept = new Map();
  const storage = { getItem: (k) => kept.get(k) ?? null, setItem: (k, v) => kept.set(k, String(v)), removeItem: (k) => kept.delete(k) };
  const i = { employees: [{ id: 'a', status: 'ACTIVE', pay_type: 'MONTHLY', salary: 15000 }], attendance: {}, records: [], from: '2026-11-01', to: '2026-11-30' };
  beforeEach(() => { kept.clear(); __resetShadowForTests(); });

  it('runs for the demo shop with the flag on, and for no other shop', async () => {
    const loadCore = vi.fn(async () => core);
    const run = buildPayRun(i); const before = JSON.stringify(run);
    expect((await shadowPayRun(DEMO_TENANT_ID, run, i, { storage, loadCore })).status).toBe('off');
    kept.set(FLAG_KEY, '1');
    expect((await shadowPayRun('another-shop', run, i, { storage, loadCore })).status).toBe('off');
    expect(loadCore).not.toHaveBeenCalled();
    expect((await shadowPayRun(DEMO_TENANT_ID, run, i, { storage, loadCore })).status).toBe('same');
    expect(shadowStats(storage).where.payroll).toMatchObject({ compared: 1, same: 1 });
    expect(JSON.stringify(run)).toBe(before);
  });

  it('never throws, whatever it is given', async () => {
    kept.set(FLAG_KEY, '1');
    for (const bad of [null, {}, { items: [null] }]) expect(['skipped', 'failed']).toContain((await shadowPayRun(DEMO_TENANT_ID, bad, i, { storage, loadCore: async () => core })).status);
  });
});
