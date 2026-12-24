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
const FIELDS = ['base', 'lost', 'pf', 'esi', 'tax', 'tds', 'net'];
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
 * 'pay-half-rupee' when all that differs is a figure of exactly 50 paise that
 * the binary sum left a hair below, one rupee less, and what follows from it:
 * with the server's own pay put in, everything else agrees.
 */
function classOf(core, input, web, rust) {
  const low = (w, c) => c - w === 100;
  const lines = input.lines.map((l, i) => (['base', 'lost'].every((k) => web[i][k] === rust[i][k] || (low(web[i][k], rust[i][k]) && onHalf(l, k)))
    ? { ...l, salary: [], wages_e4: [web[i].base * 100] } : null));
  if (lines.includes(null)) return 'unexplained';
  const again = ask(core, { ...input, lines });
  const agrees = (w, c, l) => FIELDS.every((k) => k === 'lost' || w[k] === c[k]
    || (k === 'net' && low(w[k], c[k]) && Math.abs(l.extras) % 100 === 50));
  return web.every((w, i) => agrees(w, again[i], input.lines[i])) ? 'pay-half-rupee' : 'unexplained';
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
