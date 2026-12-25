/**
 * The Rust core as a silent second opinion on a pay run: what the payroll-run
 * server function answered (lib/payRun, lib/monthlyPay, lib/statutory) against
 * the core's copy of the same rule on exact numbers
 * (desktop-rs/core/src/payroll.rs).
 *
 * Taken from the answer as given: the days (run, salary cycle, absent, worked)
 * and what earlier runs paid. The rates and slabs are the ones in
 * lib/statutory.js; the core has none of its own.
 *
 * Same promises and the same switch as shadow.js: the demo shop and the browser
 * flag only, fire and forget, never throws, shows nothing, changes nothing,
 * calls no server.
 */
import { shadowEnabled, runShadow, coreUsable, exactScaled } from './shadow';
import { browserStorage } from './flag';
import { isDayRate } from '../payRun';
import { coveredForWindow } from '../payrollPeriods';
import {
  EPF_EMPLOYEE_RATE, EPF_WAGE_CEILING, ESI_EMPLOYEE_RATE, ESI_WAGE_LIMIT, PT_ANNUAL_CAP, PT_TABLES, professionalTax,
} from '../statutory';

const paise = (n) => Math.round((Number(n) || 0) * 100) || 0;
const money = (v) => exactScaled(v || 0, 100);
const DEDUCTIONS = ['Provident fund', 'ESI', 'Professional tax', 'TDS'];
const TAKEN = ['pf', 'esi', 'tax', 'tds'];
const FIELDS = ['base', 'lost', ...TAKEN, 'net'];
const OPEN = 1e11; // the top slab has no end
const MONTHS = { MONTHLY: 1, HALF_YEARLY: 6, ANNUAL: 12 };

const rates = () => [
  Math.round(EPF_EMPLOYEE_RATE * 1e6), EPF_WAGE_CEILING * 100, Math.round(ESI_EMPLOYEE_RATE * 1e6), ESI_WAGE_LIMIT * 100, PT_ANNUAL_CAP * 100,
];

/** A state's slabs as the core takes them; empty when it has none. */
function slabsOf(state) {
  const table = PT_TABLES[professionalTax({ state, monthlyGross: 0 })?.state];
  if (!table?.slabs) return [];
  return [MONTHS[table.basis], ...table.slabs.flatMap(([upTo, tax]) => [upTo === Infinity ? OPEN : upTo * 100, tax * 100])];
}

/** One person as the core's JSON, or { skip: reason }. */
function toCorePerson(item, emp, records, { from, to }) {
  if (!emp) return { skip: 'employee' };
  const covered = coveredForWindow({ from, to, employeeId: item.employeeId, records });
  // The server read the saved runs itself: go on only when the page holds the same ones.
  if (covered.base !== (Number(item.alreadyPaid) || 0)) return { skip: 'earlier-runs' };
  const salary = isDayRate(item.payType) ? [] : [money(item.salary), item.cycleDays, item.periodDays, (Number(item.lopDays) || 0) * 2];
  const wages = isDayRate(item.payType) ? Object.values(item.dayPay || {}).map((w) => exactScaled(w, 10000)) : [];
  if ([...salary, ...wages].some((n) => !Number.isInteger(n) || n < 0)) return { skip: 'pay' };
  const tds = money(emp.tds_monthly);
  const parts = [item.overtime, item.commission, item.bonus, item.deductions].map(money);
  if (tds == null || parts.includes(null)) return { skip: 'amount' };
  const taken = [...DEDUCTIONS, '*'].map((k) => covered.statutory[k] || 0);
  return {
    person: {
      salary,
      wages_e4: wages,
      takes: [emp.epf_enabled ? (emp.epf_on_full_wage ? 2 : 1) : 0, emp.esi_enabled ? 1 : 0, Math.max(0, tds)],
      slabs: emp.professional_tax_state ? slabsOf(emp.professional_tax_state) : [],
      before: [covered.base, ...taken].map((n) => n * 100),
      extras: parts[0] + parts[1] + parts[2] - parts[3],
    },
  };
}

/**
 * A run as the core's JSON, or { skip: reason }.
 * @param run      what the server answered: { from, to, items, held }
 * @param context  { employees, records }: the page's own lists; records null = not known
 */
export function toCorePayRun(run, { employees = [], records = null } = {}) {
  if (!records) return { skip: 'earlier-runs' };
  const byId = new Map(employees.map((e) => [String(e.id), e]));
  const lines = [];
  for (const item of [...(run?.items || []), ...(run?.held || [])]) {
    const p = toCorePerson(item, byId.get(String(item.employeeId)), records, run);
    if (p.skip) return p;
    lines.push(p.person);
  }
  if (!lines.length) return { skip: 'empty' };
  return { run: { rates: rates(), lines } };
}

/** What the server answered, paise: one object a person, held staff last. */
function answered(run) {
  const amount = (item, label) => paise((item.statutoryLines || []).find((l) => l.label === label)?.amount);
  return [...(run.items || []), ...(run.held || [])].map((i) => ({
    base: paise(i.basePay), lost: paise(i.lopAmount),
    pf: amount(i, DEDUCTIONS[0]), esi: amount(i, DEDUCTIONS[1]), tax: amount(i, DEDUCTIONS[2]), tds: amount(i, DEDUCTIONS[3]),
    net: paise(i.netPay),
  }));
}

function ask(core, input) {
  const reply = JSON.parse(core.pay_run(JSON.stringify(input)));
  if (reply?.ok !== true) throw Object.assign(new Error('refused'), { reply });
  return reply.lines.map((l) => Object.fromEntries(FIELDS.map((k, n) => [k, Number(l[n])])));
}

const HALF = (n, d) => (n % d) * BigInt(2) === d;
/** Is the exact pay, or the exact pay lost, a whole number of rupees and 50 paise? */
function onHalf({ salary: [salary, cycle, period, lost], wages_e4: wages }, what) {
  if (salary == null) return what === 'base' && HALF(BigInt(wages.reduce((t, w) => t + w, 0)), BigInt(10000));
  const halves = (h) => HALF(BigInt(salary) * BigInt(h), BigInt(cycle * 200));
  return what === 'base' ? halves(Math.max(0, period * 2 - lost)) : halves(lost) || halves(period * 2);
}

/**
 * Did the server spread an earlier run's deduction total as fairly as the core,
 * and only give a last rupee to another line that had an equal claim to it?
 * @param due  each deduction before that total comes off  @param left  after it, as answered (paise)
 * @param total  the earlier total (paise)
 */
function sameClaims(due, left, total) {
  const rupees = due.map((v) => BigInt(v / 100)); const pool = rupees.reduce((t, v) => t + v, 0n);
  const rest = BigInt(total / 100) < pool ? BigInt(total / 100) : pool;
  const took = due.map((v, i) => BigInt(v - left[i]) / 100n);
  if (due.some((v, i) => (v - left[i]) % 100)) return false; // a claim is in whole rupees
  if (rest <= 0n || took.reduce((t, v) => t + v, 0n) !== rest) return false;
  const claims = rupees.map((v, i) => ({ odd: took[i] - (rest * v) / pool, part: (rest * v) % pool }));
  // A whole rupee more only where the part left over is no smaller than any that got none.
  return claims.every((c) => c.odd === 0n || c.odd === 1n)
    && claims.every((c) => c.odd === 0n || claims.every((o) => o.odd === 1n || o.part <= c.part));
}

/**
 * 'pay-half-rupee' when all that differs is a figure of exactly 50 paise that
 * the binary sum left a hair below, one rupee less, and what follows from it:
 * with the server's own pay put in, everything else agrees.
 *
 * 'pay-deduction-tie' when all that differs is which deduction took the last
 * rupee of an earlier total saved without its parts, and two had an equal claim
 * (sameClaims): the core takes the first, the binary shares can pick the other.
 * The sum and the net pay are the same.
 */
function classOf(core, input, web, rust) {
  const low = (w, c) => c - w === 100;
  let half = false;
  const lines = input.lines.map((l, i) => {
    const off = ['base', 'lost'].filter((k) => web[i][k] !== rust[i][k]);
    if (!off.every((k) => low(web[i][k], rust[i][k]) && onHalf(l, k))) return null;
    half ||= off.length > 0;
    return { ...l, salary: [], wages_e4: [web[i].base * 100] };
  });
  if (lines.includes(null)) return 'unexplained';
  const again = ask(core, { ...input, lines });
  const due = ask(core, { ...input, lines: lines.map((l) => ({ ...l, before: l.before.with(5, 0) })) });
  const of = (row) => TAKEN.map((k) => row[k]);
  const agrees = (w, c, l, n) => {
    if (w.base !== c.base) return false;
    if (w.net !== c.net) {
      if (!(low(w.net, c.net) && Math.abs(l.extras) % 100 === 50)) return false;
      half = true;
    }
    return TAKEN.every((k) => w[k] === c[k]) || sameClaims(of(due[n]), of(w), l.before[5]);
  };
  if (!web.every((w, i) => agrees(w, again[i], input.lines[i], i))) return 'unexplained';
  return half ? 'pay-half-rupee' : 'pay-deduction-tie';
}

export function comparePayRun(core, mapped, run) {
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  try {
    const web = answered(run);
    const rust = ask(core, mapped.run);
    const paid = (run.items || []).length;
    const total = (rows, k) => rows.slice(0, paid).reduce((t, r) => t + r[k], 0);
    const flat = (rows, totals) => Object.fromEntries([
      ...rows.flatMap((r, i) => FIELDS.map((k) => [`line:${i}:${k}`, r[k]])), ...totals,
    ]);
    const w = flat(web, [['totalBase', paise(run.totalBase)], ['totalNet', paise(run.totalNet)]]);
    const c = flat(rust, [['totalBase', total(rust, 'base')], ['totalNet', total(rust, 'net')]]);
    const fields = Object.keys(w).filter((k) => w[k] !== c[k]);
    if (!fields.length) return { status: 'same', fields, web: w, core: c };
    // The totals must be the sum of the server's own lines, whatever else differs.
    const adds = w.totalBase === total(web, 'base') && w.totalNet === total(web, 'net');
    return { status: 'different', fields, web: w, core: c, cls: adds ? classOf(core, mapped.run, web, rust) : 'unexplained' };
  } catch (e) {
    if (e.reply) return { status: 'core-error', error: e.reply.error || null };
    throw e;
  }
}

/** Fire and forget, when the Payroll page has a run's figures (hooks/usePayRunPreview). */
export function shadowPayRun(tenantId, run, context, deps = {}) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    if (!coreUsable() || !shadowEnabled(tenantId, storage)) return Promise.resolve({ status: 'off' });
    const mapped = toCorePayRun(run, context); // copied now: numbers only, no names, no ids
    return runShadow('payroll', storage, deps, mapped.run || mapped, (core) => comparePayRun(core, mapped, run));
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}
