/**
 * The Rust core as a silent second opinion on Customer ageing (Reports,
 * lib/receivableAging): how old each unpaid bill is, its age group, and what
 * each customer and everybody owes, against the same rule on whole numbers
 * (desktop-rs/core/src/ageing.rs). What is unpaid on each bill is the server's
 * (get_unpaid_sales) and is taken as given.
 *
 * Same promises and the same switch as shadow.js: the demo shop and the browser
 * flag only, fire and forget, never throws, shows nothing, changes nothing,
 * calls no server.
 */
import { shadowEnabled, runShadow, coreUsable, exactScaled } from './shadow';
import { browserStorage } from './flag';

const GROUPS = ['0-30', '31-60', '61-90', '91-120', '120+'];
const FIELDS = ['total', ...GROUPS, 'bills', 'oldest'];
const paise = (n) => Math.round((Number(n) || 0) * 100) || 0;
const dayOf = (d) => { const m = /^(\d{4})-(\d\d)-(\d\d)/.exec(String(d ?? '')); return m ? Number(m[1] + m[2] + m[3]) : null; };
const nameOf = (b) => b.client_id || `name:${b.client_name}`;

/** What the report was given, as the core's JSON, or { skip: reason }. */
export function toCoreAgeing(unpaid, clients, today) {
  const who = new Map();
  const bills = (unpaid || []).map((b) => {
    if (!who.has(nameOf(b))) who.set(nameOf(b), who.size);
    return [dayOf(b.sale_date), who.get(nameOf(b)), exactScaled(b.unpaid || 0, 10000)];
  });
  const owed = (clients || []).map((c) => exactScaled(c.outstanding_balance || 0, 100));
  const day = dayOf(today);
  if (day == null || bills.some((b) => b[0] == null)) return { skip: 'date' };
  if (owed.includes(null) || bills.some((b) => b[2] == null)) return { skip: 'amount' };
  return {
    input: { today: day, customers: who.size, bills },
    outstanding: owed.reduce((t, n) => t + n, 0),
    who: [...who.keys()], ids: (unpaid || []).map((b) => b.sale_id), // for compareAgeing only, never kept
  };
}

function figures(core, { outstanding }, input) {
  const reply = JSON.parse(core.receivable_ageing(JSON.stringify(input)));
  if (reply?.ok !== true) throw Object.assign(new Error('refused'), { reply });
  const all = reply.all.map(Number);
  return Object.fromEntries([
    ...reply.customers.flatMap((c, n) => FIELDS.map((k, i) => [`customer:${n}:${k}`, Number(c[i])])),
    ['total', all[0]], ...GROUPS.map((g, i) => [g, all[i + 1]]),
    ['over30', all[0] - all[1]], ['over90', all[4] + all[5]],
    ['outstanding', outstanding], ['difference', all[0] - outstanding],
  ]);
}

/** @param aging  buildAging's answer */
export function compareAgeing(core, mapped, aging) {
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  try {
    const byName = new Map(aging.customers.map((c) => [nameOf(c), c]));
    const plain = (k, v) => (k === 'bills' || k === 'oldest' ? v : paise(v));
    const web = Object.fromEntries([
      ...mapped.who.flatMap((name, n) => FIELDS.map((k) => [`customer:${n}:${k}`, plain(k, byName.get(name)?.[k])])),
      ['total', paise(aging.total)], ...GROUPS.map((g) => [g, paise(aging.totals[g])]),
      ...['over30', 'over90', 'outstanding', 'difference'].map((k) => [k, paise(aging[k])]),
    ]);
    const differ = (rust) => Object.keys(web).filter((k) => web[k] !== rust[k]);
    const rust = figures(core, mapped, mapped.input);
    const fields = differ(rust).slice(0, 20); // a shop can have hundreds of customers
    if (!fields.length) return { status: 'same', fields };
    const only = (o) => Object.fromEntries(fields.map((k) => [k, o[k]]));
    // Half a paisa that the binary number put a hair below: with the page's own
    // rounding of those bills put in, everything else agrees.
    const shown = new Map(aging.bills.map((b) => [b.sale_id, paise(b.unpaid)]));
    const bills = mapped.input.bills.map((b, n) => (b[2] % 100 === 50 && b[2] - shown.get(mapped.ids[n]) * 100 === 50 ? b.with(2, b[2] - 50) : b));
    const cls = differ(figures(core, mapped, { ...mapped.input, bills })).length ? 'unexplained' : 'ageing-half-paisa';
    return { status: 'different', fields, web: only(web), core: only(rust), cls };
  } catch (e) {
    if (e.reply) return { status: 'core-error', error: e.reply.error || null };
    throw e;
  }
}

/** Fire and forget: the report has its figures (`aging`) from the server's rows. */
export function shadowAgeing(tenantId, unpaid, clients, today, aging, deps = {}) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    if (!coreUsable() || !shadowEnabled(tenantId, storage)) return Promise.resolve({ status: 'off' });
    const mapped = toCoreAgeing(unpaid, clients, today); // copied now
    return runShadow('ageing', storage, deps, mapped.input || mapped, (core) => compareAgeing(core, mapped, aging)); // kept: numbers and days only
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}
