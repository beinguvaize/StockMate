import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, beforeAll, beforeEach, afterEach, vi } from 'vitest';

vi.mock('../supabase', () => ({ supabase: {}, restInsert: async () => ({}), restUpdate: async () => ({}) }));
import { emiOf, loanStats } from '../../hooks/useAccounts';
import { toCoreLoan, compareLoan, shadowLoan } from './loanShadow';
import { shadowStats, FLAG_KEY, DEMO_TENANT_ID, __resetShadowForTests } from './shadow';
import { rng, pick, int } from './genBills';
import * as core from './pkg/bookledger_core_wasm.js';

const file = (p) => fileURLToPath(new URL(p, import.meta.url));
beforeAll(() => { core.initSync({ module: readFileSync(file('./pkg/bookledger_core_wasm_bg.wasm')) }); });

/** payEMI's own sums, pinned to the source below. */
function pay(loan, payments, amount) {
  const st = loanStats(loan, payments);
  const amt = Math.min(Math.round(Number(amount) || st.emi), st.outstanding + Math.round(st.outstanding * ((Number(loan.loan_rate) || 0) / 12 / 100)));
  const interest = Math.round(st.outstanding * ((Number(loan.loan_rate) || 0) / 12 / 100));
  return { emi: st.emi, outstanding: st.outstanding, interest_paid: st.interestPaid, principal_paid: st.principalPaid, amount: amt, interest, principal: Math.max(0, amt - interest) };
}

// ── The judge: exact fractions, another way round than the core ─────────────
const frac = (v) => { const [i, f = ''] = String(v).split('.'); return [BigInt(i + f), 10n ** BigInt(f.length)]; };
/** n / d in whole rupees, half up, as paise. */
const rupee = (n, d) => Number((2n * n + d) / (2n * d)) * 100;
function judgeEmi(loan) {
  const [p, pd] = frac(loan.loan_principal); const [r, rd] = frac(loan.loan_rate);
  // What n instalments are worth today: the sum of (b/a)^k, with 1 + r = a/b.
  const b = 1200n * rd; const a = b + r;
  let worth = 0n; let bk = 1n;
  for (let k = 1; k <= loan.loan_tenure_months; k += 1) { bk *= b; worth = worth * a + bk; }
  return rupee(p * a ** BigInt(loan.loan_tenure_months), pd * worth);
}
function judgePayment(loan, payments, amount, emi) {
  const [r, rd] = frac(loan.loan_rate);
  const charge = (paise) => rupee(BigInt(paise) * r, 100n * 1200n * rd);
  const whole = (paise) => Math.floor((paise + 50) / 100) * 100;
  let owed = Math.round(loan.loan_principal * 100); const out = { emi, interest_paid: 0, principal_paid: 0 };
  for (const { amount: x } of payments) {
    const i = charge(owed); const p = Math.min(whole(Math.round(x * 100)) - i, whole(owed));
    owed = Math.max(0, owed - p); out.interest_paid += i; out.principal_paid += p;
  }
  out.outstanding = whole(owed);
  out.interest = charge(out.outstanding);
  out.amount = Math.min(amount == null ? emi : whole(Math.round(amount * 100)), out.outstanding + out.interest);
  out.principal = Math.max(0, out.amount - out.interest);
  return out;
}

const RATES = [0, 6, 7.5, 8.75, 9, 10.5, 12, 13.25, 15, 18, 24, 36];
const genLoan = (r) => ({
  loan_principal: pick(r, [int(r, 1, 500) * 1000, int(r, 100, 999999), int(r, 10000, 99999999) / 100]),
  loan_rate: r() < 0.8 ? pick(r, RATES) : int(r, 1, 3600) / 100,
  loan_tenure_months: pick(r, [3, 6, 12, 18, 24, 36, 48, 60, 84, 120, 240, 360]),
});
const run = (cases) => {
  const n = {}; const coreWrong = []; const odd = []; let most = 0; let webWrong = 0;
  for (const { loan, payments, amount, saved, want } of cases) {
    const c = compareLoan(core, toCoreLoan(loan, payments, amount), saved);
    const k = c.status === 'different' ? c.cls : c.status;
    n[k] = (n[k] || 0) + 1;
    if (!c.core || k === 'unexplained') { odd.push({ loan, payments, amount, c }); continue; }
    if (Object.keys(c.core).some((f) => c.core[f] !== want[f])) coreWrong.push({ loan, payments, amount, c, want });
    if (Object.keys(c.web).some((f) => c.web[f] !== want[f])) webWrong += 1;
    for (const f of c.fields) most = Math.max(most, Math.abs(c.web[f] - c.core[f]) / 100);
  }
  expect(coreWrong.slice(0, 2)).toEqual([]);
  expect(odd.slice(0, 2)).toEqual([]);
  return { ...n, webWrong, mostRupees: most };
};

describe('a loan: the Rust core against the page', () => {
  it('3,000 made-up instalments', () => {
    const r = rng(20261230);
    expect(run(Array.from({ length: 3000 }, () => {
      const loan = genLoan(r);
      return { loan, saved: { emi: emiOf(loan.loan_principal, loan.loan_rate, loan.loan_tenure_months) }, want: { emi: judgeEmi(loan) } };
    }))).toEqual({ same: 3000, webWrong: 0, mostRupees: 0 });
  }, 60000);

  it('3,000 made-up repayments, after 0 to 40 earlier ones', () => {
    const r = rng(20261231);
    expect(run(Array.from({ length: 3000 }, () => {
      const loan = genLoan(r);
      loan.loan_emi = emiOf(loan.loan_principal, loan.loan_rate, loan.loan_tenure_months);
      const some = () => pick(r, [loan.loan_emi, loan.loan_emi, int(r, 1, 2 * loan.loan_emi + 10), int(r, 100, 500000) / 100]);
      const payments = Array.from({ length: pick(r, [0, 1, 2, 5, 12, 40]) }, () => ({ amount: some() }));
      const amount = pick(r, [null, null, some()]);
      return { loan, payments, amount, saved: pay(loan, payments, amount), want: judgePayment(loan, payments, amount, loan.loan_emi * 100) };
    }).filter((c) => c.saved.outstanding > 0))).toEqual({ same: 2657, 'loan-half-rupee': 2, webWrong: 2, mostRupees: 1 });
  }, 60000);

  it('the page still works a repayment out that way', () => {
    const src = readFileSync(file('../../hooks/useAccounts.js'), 'utf8');
    for (const s of [
      'const amt = Math.min(Math.round(Number(amount) || st.emi), st.outstanding + Math.round(st.outstanding * ((Number(loan.loan_rate) || 0) / 12 / 100)));',
      'const interest = Math.round(st.outstanding * ((Number(loan.loan_rate) || 0) / 12 / 100));',
      'const principal = Math.max(0, amt - interest);',
    ]) expect(src).toContain(s);
  });
});

describe('what the core is given', () => {
  const loan = { loan_principal: 1000.5, loan_rate: 12.5, loan_tenure_months: 12, loan_emi: 89, name: 'secret', lender: 'secret' };
  it('numbers only', () => {
    expect(toCoreLoan(loan, [{ amount: 89, note: 'secret' }], '50.25')).toEqual({ loan: { principal_paise: 100050, rate_pct: '12.5', months: 12, emi_paise: 8900, paid_paise: [8900], asked_paise: 5025 } });
    expect(toCoreLoan({ ...loan, loan_emi: null }, undefined, 0).loan).toEqual({ principal_paise: 100050, rate_pct: '12.5', months: 12, paid_paise: [] });
  });
  it('what it cannot take is skipped with a reason', () => {
    const skip = (over, p, a) => toCoreLoan({ ...loan, ...over }, p, a).skip;
    expect([skip({ loan_principal: 1.234 }), skip({ loan_principal: -1 }), skip({ loan_rate: -1 }), skip({ loan_rate: 1000 }), skip({ loan_tenure_months: 1.5 }), skip({ loan_tenure_months: 601 }), skip({ loan_emi: 1.234 }), skip({}, [{ amount: -1 }]), skip({}, [], 1.234)])
      .toEqual(['principal', 'principal', 'rate', 'rate', 'months', 'months', 'emi', 'payment', 'payment']);
  });
});

describe('the switch', () => {
  const memory = (init = {}) => { const m = new Map(Object.entries(init)); return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, String(v)), removeItem: (k) => m.delete(k) }; };
  let warn;
  beforeEach(() => { __resetShadowForTests(); warn = vi.spyOn(console, 'warn').mockImplementation(() => {}); });
  afterEach(() => warn.mockRestore());
  const loan = { loan_principal: 1000, loan_rate: 12, loan_tenure_months: 12 };

  it('the core is not loaded when off; counted as "loan" when on; bad input never throws', async () => {
    const load = vi.fn(() => core); const on = memory({ [FLAG_KEY]: '1' });
    const call = (t, storage) => shadowLoan(t, loan, [], null, { emi: 89 }, { storage, loadCore: load });
    expect(await call('another-shop', on)).toEqual({ status: 'off' });
    expect(await call(DEMO_TENANT_ID, memory())).toEqual({ status: 'off' });
    expect(load).not.toHaveBeenCalled();
    expect((await call(DEMO_TENANT_ID, on)).status).toBe('same');
    expect(shadowStats(on).where.loan).toMatchObject({ compared: 1, same: 1 });
    await expect(shadowLoan(DEMO_TENANT_ID, null, null, null, null, { storage: on, loadCore: load })).resolves.toBeTruthy();
  });
  it('the page calls it after a loan and after a repayment is saved, and never waits for it', () => {
    const src = readFileSync(file('../../hooks/useAccounts.js'), 'utf8');
    expect(src.match(/shadowLoan\(/g)).toHaveLength(2);
    expect(src).not.toMatch(/(await|=) shadowLoan\(/);
  });
});
