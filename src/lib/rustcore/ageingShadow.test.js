import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll, beforeEach, afterEach, vi } from 'vitest';
import { buildAging } from '../receivableAging';
import { toCoreAgeing, compareAgeing, shadowAgeing } from './ageingShadow';
import { shadowStats, shadowDifferences, FLAG_KEY, DEMO_TENANT_ID, __resetShadowForTests } from './shadow';
import { rng, pick, int } from './genBills';
import * as core from './pkg/bookledger_core_wasm.js';

const file = (p) => fileURLToPath(new URL(p, import.meta.url));
beforeAll(() => { core.initSync({ module: readFileSync(file('./pkg/bookledger_core_wasm_bg.wasm')) }); });

/**
 * A made-up shop is drawn from the AGE of each bill; its date is written from
 * that. The judge knows the ages and the amounts in 1/10,000 rupee, and never
 * reads a date, so it shares nothing with the page or with the core.
 */
const EDGES = [0, 1, 29, 30, 31, 59, 60, 61, 89, 90, 91, 119, 120, 121, 150, 151, 365, 1461];
function shop(r, fine) {
  const now = Date.UTC(int(r, 2020, 2032), int(r, 0, 11), int(r, 1, 28));
  const people = int(r, 1, 12);
  const truth = Array.from({ length: int(r, 0, 40) }, (_, i) => ({
    id: `S${i}`, who: int(r, 0, people - 1), age: pick(r, [pick(r, EDGES), int(r, 0, 400), -int(r, 1, 40)]),
    e4: fine && r() < 0.3 ? int(r, 1, 999999) * 100 + 50 : int(r, 1, 999999) * 100,
  }));
  const iso = (age) => new Date(now - age * 864e5).toISOString().slice(0, 10);
  return {
    truth, today: iso(0),
    unpaid: truth.map((t) => ({ sale_id: t.id, client_id: t.who % 5 ? `C${t.who}` : null, client_name: `secret ${t.who}`, phone: 'secret', sale_date: iso(t.age), unpaid: t.e4 / 10000 })),
    clients: Array.from({ length: people }, () => ({ outstanding_balance: int(r, -99999, 9999999) / 100 })),
  };
}
function judge({ truth }) {
  const group = (a) => (a > 150 ? 6 : a > 120 ? 5 : a > 90 ? 4 : a > 60 ? 3 : a > 30 ? 2 : 1);
  const row = (ts) => ts.reduce((o, t) => { const p = Number((BigInt(t.e4) + 50n) / 100n); o[0] += p; o[group(t.age)] += p; o[7] += 1; o[8] = Math.max(o[8], t.age); return o; }, [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]).map(String);
  const order = [...new Set(truth.map((t) => t.who))];
  return { ok: true, customers: order.map((w) => row(truth.filter((t) => t.who === w))), all: row(truth) };
}
function run(seed, count, fine) {
  const r = rng(seed); const n = {}; const odd = []; let bills = 0; let coreWrong = 0;
  for (let i = 0; i < count; i += 1) {
    const s = shop(r, fine); const mapped = toCoreAgeing(s.unpaid, s.clients, s.today);
    const c = compareAgeing(core, mapped, buildAging(s.unpaid, s.clients, s.today));
    const k = c.status === 'different' ? c.cls : c.status;
    n[k] = (n[k] || 0) + 1; bills += s.truth.length;
    if (k === 'unexplained' || !mapped.input) { odd.push(c); continue; }
    if (core.receivable_ageing(JSON.stringify(mapped.input)) !== JSON.stringify(judge(s))) coreWrong += 1;
  }
  expect(odd.slice(0, 1)).toEqual([]);
  return { ...n, bills, coreWrong };
}

describe('ageing: the Rust core against the report', () => {
  it('20,000 made-up shops', () => { expect(run(20270201, 20000, false)).toEqual({ same: 20000, bills: 400817, coreWrong: 0 }); }, 120000);
  it('3,000 with half a paisa unpaid', () => { expect(run(20270202, 3000, true)).toEqual({ same: 2042, 'ageing-half-paisa': 958, bills: 60285, coreWrong: 0 }); }, 120000);
  it('numbers and days only; what it cannot take is skipped with a reason', () => {
    const bill = { sale_id: 'secret', client_name: 'secret', sale_date: '2026-11-03', unpaid: 1.005 };
    expect(toCoreAgeing([bill], [{ outstanding_balance: 2.5 }], '2026-12-24')).toMatchObject({ input: { today: 20261224, customers: 1, bills: [[20261103, 0, 10050]] }, outstanding: 250 });
    expect([toCoreAgeing([{ ...bill, sale_date: null }], [], '2026-12-24').skip, toCoreAgeing([{ ...bill, unpaid: 1.23456 }], [], '2026-12-24').skip, toCoreAgeing([], [{ outstanding_balance: 1.234 }], '2026-12-24').skip]).toEqual(['date', 'amount', 'amount']);
  });
  it('a wrong figure on the report is not explained away', () => {
    const s = shop(rng(3), false); const a = buildAging(s.unpaid, s.clients, s.today);
    expect(compareAgeing(core, toCoreAgeing(s.unpaid, s.clients, s.today), { ...a, over30: a.over30 + 7 })).toMatchObject({ cls: 'unexplained', fields: ['over30'] });
  });
});

describe('the switch', () => {
  const memory = (init = {}) => { const m = new Map(Object.entries(init)); return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) }; };
  let warn;
  beforeEach(() => { __resetShadowForTests(); warn = vi.spyOn(console, 'warn').mockImplementation(() => {}); });
  afterEach(() => warn.mockRestore());
  it('the core is not loaded when off; counted as "ageing" when on; nothing personal kept; bad input never throws', async () => {
    const load = vi.fn(() => core); const on = memory({ [FLAG_KEY]: '1' }); const s = shop(rng(4), false); const a = buildAging(s.unpaid, s.clients, s.today);
    const call = (t, storage, aging = a) => shadowAgeing(t, s.unpaid, s.clients, s.today, aging, { storage, loadCore: load });
    expect(await call('another-shop', on)).toEqual({ status: 'off' });
    expect(await call(DEMO_TENANT_ID, memory())).toEqual({ status: 'off' });
    expect(load).not.toHaveBeenCalled();
    expect((await call(DEMO_TENANT_ID, on)).status).toBe('same');
    await call(DEMO_TENANT_ID, on, { ...a, total: a.total + 1 });
    expect(shadowStats(on).where.ageing).toMatchObject({ compared: 2, same: 1, different: 1 });
    expect(JSON.stringify(shadowDifferences(on))).not.toMatch(/secret|"S\d/);
    await expect(shadowAgeing(DEMO_TENANT_ID, null, null, null, null, { storage: on, loadCore: load })).resolves.toBeTruthy();
  });
  it('the report asks it once both reads are in, and never waits for it', () => {
    const src = readFileSync(file('../../components/reports/ARAgingReport.jsx'), 'utf8');
    expect(src).toContain('const agingRead = !loading && !failure && !clientsError;');
    expect(src).toContain('if (agingRead) shadowAgeing(');
  });
});
