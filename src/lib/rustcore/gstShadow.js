/**
 * The Rust core as a silent second opinion on the GST returns (Reports): the
 * figures of GSTR-3B (utils/gstReporting, reports/gstr3bScreen, and the server's
 * own credit set-off, gst_setoff) and of GSTR-1 (reports/gstr1Figures), against
 * the same rules on whole paise (desktop-rs/core/src/gst_return.rs).
 *
 * Which bills are in the period, the GST on each and its HSN rows are the
 * server's (get_gstr3b_outward, get_gstr3b_inward, get_gstr1_outward) and are
 * taken as given. Agreement only: whether the return is right in law is for the
 * shop's accountant. The files for the portal (JSON, Excel) are not looked at.
 *
 * Same promises and the same switch as shadow.js: the demo shop and the browser
 * flag only, fire and forget, never throws, shows nothing, changes nothing,
 * calls no server.
 */
import { shadowEnabled, runShadow, coreUsable, exactScaled } from './shadow';
import { browserStorage } from './flag';
import { getStateCode } from '../../utils/gstReporting';
import { heroSum, outwardTotals, interTotals, ledgerTotals } from '../../components/reports/gstr3bScreen';

const HEADS = ['igst', 'cgst', 'sgst', 'cess'];
const TAXES = ['igst', 'cgst', 'sgst'];
const VALUES = ['taxable', ...TAXES];
const LONG = ['integratedTax', 'centralTax', 'stateTax', 'cess'];
const MOST = 20000; // rows the core takes
const paise = (n) => Math.round((Number(n) || 0) * 100) || 0;
const given = (o, keys) => keys.map((k) => exactScaled(o?.[k] ?? 0, 100));
const bad = (rows) => rows.some((r) => r.includes(null));

/** The four server answers behind a GSTR-3B, as the core's JSON, or { skip: reason }. */
export function toCoreGstr3b(outward, inward, gstr1, setoff) {
  const s31 = outward?.section3_1 || {};
  const net = given(inward?.itc, HEADS);
  const before = inward?.itc_before_returns ? [...given(inward.itc_before_returns, TAXES), net[3]] : net;
  const [taxed, inter, credit, bills] = [
    ['a', 'b', 'c', 'd', 'e'].map((k) => given(s31[k], ['taxable', ...HEADS])),
    (outward?.section3_2 || []).map((r) => given(r, ['taxable', 'igst'])),
    [before, net, given(inward?.ineligible, HEADS)],
    [given(gstr1?.totals, VALUES), given(gstr1?.returns, VALUES)],
  ];
  const lists = [taxed, inter, credit, bills];
  if (lists.some(bad)) return { skip: 'amount' };
  if (inter.length > MOST) return { skip: 'too-many-rows' };
  // The set-off is read on its own: a bill saved between the reads is in one only.
  if (setoff?.credit) {
    const [owed, credit, back, below] = [setoff.liability, setoff.credit, setoff.reversal_owed, setoff.liability_below_zero].map((o) => given(o, HEADS));
    if (HEADS.some((_, h) => owed[h] - back[h] - below[h] !== taxed[0][h + 1] || credit[h] - back[h] !== net[h])) return { skip: 'reads-apart' };
  }
  return { input: { lists } };
}

/** What the core gives for `input`, a list of numbers a line. */
function ask(fn, input) {
  const reply = JSON.parse(fn(JSON.stringify(input)));
  if (reply?.ok !== true) throw Object.assign(new Error('refused'), { reply });
  return reply.lines.map((l) => l.map(Number));
}

/** Names a line of the core: { 'name:key': number }. */
const named = (name, keys, line) => keys.map((k, n) => [`${name}:${k}`, line[n]]);

/** `why(fields, web, rust)` names a difference, or gives nothing. */
function compare(fn, mapped, webRows, rustRows, why) {
  if (mapped.skip) return { status: 'skipped', reason: mapped.skip };
  let lines;
  try { lines = ask(fn, mapped.input); } catch (e) {
    if (e.reply) return { status: 'core-error', error: e.reply.error || null };
    throw e;
  }
  const web = Object.fromEntries(webRows);
  const rust = Object.fromEntries(rustRows(lines));
  const all = [...new Set([...Object.keys(web), ...Object.keys(rust)])].filter((k) => web[k] !== rust[k]);
  if (!all.length) return { status: 'same', fields: [] };
  const fields = all.slice(0, 20);
  const only = (o) => Object.fromEntries(fields.map((k) => [k, o[k]]));
  return { status: 'different', fields, web: only(web), core: only(rust), cls: why(all, web, rust) || 'unexplained' };
}

const STEPS = ['liability', 'viaItc', 'itcUsed', 'cash', 'itcClosing'];
const TIE = ['taxable', ...TAXES, 'tax'];

/** @param page  { gstr3b, tieoutRows, itcLedgerRows } as the report has them */
export function compareGstr3b(core, mapped, { gstr3b, tieoutRows, itcLedgerRows }) {
  const { setoff, section4, summary } = gstr3b;
  const of = (o, keys) => keys.map((k) => paise(o?.[k]));
  const top = heroSum(setoff);
  const ledger = ledgerTotals(itcLedgerRows, setoff.loaded);
  const web = [
    ...named('3.1', ['taxable', ...HEADS], of(outwardTotals(gstr3b.section3_1), ['taxable', ...LONG])),
    ...named('3.2', ['taxable', 'igst'], of(interTotals(gstr3b.section3_2), ['taxable', 'igst'])),
    ...STEPS.flatMap((s) => named(s, HEADS, of(setoff[s], HEADS))),
    ...named('all', STEPS, [top.tax, top.itc, ledger.utilised, setoff.cashTotal, setoff.leftoverTotal].map(paise)),
    ...named('reversed', HEADS, of(section4[1], LONG)),
    ...named('all', ['net-credit', 'not-claimable'], of(summary, ['totalITC', 'ineligibleITC'])),
    ...tieoutRows.flatMap((r, n) => named(`tie:${TIE[n]}`, ['gstr1', 'gstr3b', 'variance', 'matched'], [paise(r.gstr1), paise(r.gstr3b), paise(r.variance), Number(r.status === 'MATCHED')])),
    ...named('ledger', HEADS, itcLedgerRows.map((r) => paise(r.closing))), ['ledger:all', paise(ledger.closing)],
  ];
  const rust = (l) => [
    ...named('3.1', ['taxable', ...HEADS], l[0]), ...named('3.2', ['taxable', 'igst'], l[1]),
    ...STEPS.flatMap((s, n) => named(s, HEADS, l[2 + n])),
    ...named('all', STEPS, l[7]), ...named('reversed', HEADS, l[8]), ...named('all', ['net-credit', 'not-claimable'], l[9]),
    ...TIE.flatMap((k, n) => named(`tie:${k}`, ['gstr1', 'gstr3b', 'variance', 'matched'], l[10 + n])),
    // The ledger closes with what the set-off left.
    ...named('ledger', HEADS, l[6]), ['ledger:all', l[7][4]],
  ];
  return compare(core.gstr3b, mapped, web, rust, (fields, w, r) => {
    const net = mapped.input.lists[2][1];
    const below = HEADS.filter((_, h) => net[h] < 0);
    const extra = below.reduce((t, k) => t + net[HEADS.indexOf(k)], 0);
    const explained = (f) => (f === 'ledger:all' ? w[f] === r[f] + extra : below.some((k) => f === `ledger:${k}` && w[f] === net[HEADS.indexOf(k)]));
    return fields.every(explained) && 'gst-reversed-above-credit';
  });
}

/** The server's GSTR-1 answer as the core's JSON, or { skip: reason }. */
export function toCoreGstr1(g) {
  const places = new Map();
  const placeOf = (b) => {
    const label = b.place_of_supply || '';
    const key = getStateCode(label) || label;
    if (!places.has(key)) places.set(key, places.size);
    return places.get(key);
  };
  const bills = (g?.bills || []).map((b) => [b.b2b ? 1 : 0, b.inter ? 1 : 0, ...given(b, ['value', ...VALUES])]);
  // A rate in 1/10,000 of a percent; -1 where none was saved.
  const rates = (g?.bills || []).flatMap((b, n) => (b.rates || []).map((r) => [n, placeOf(b), r.rate == null || r.rate === '' ? -1 : exactScaled(r.rate, 10000), ...given(r, VALUES)]));
  const lists = [bills, rates, (g?.hsn || []).map((h) => given(h, VALUES))];
  if (lists.some(bad)) return { skip: 'amount' };
  if (lists.some((rows) => rows.length > MOST)) return { skip: 'too-many-rows' };
  // The server's own period totals: not asked of the core, only to tell its rounding from a page's fault.
  return { input: { lists }, totals: given(g?.totals, ['value', ...VALUES]) };
}

const SUMS = ['bills', 'value', ...VALUES];

/** @param gstr1  gstr1FromServer's answer  @param totals  gstr1Totals' */
export function compareGstr1(core, mapped, gstr1, totals) {
  const row = (o, keys) => keys.map((k) => paise(o[k]));
  const all = gstr1.totals;
  const web = [
    ...named('all', SUMS, [gstr1.docs[0].total, paise(all.invoiceValue), ...row(all, VALUES)]),
    ...named('b2b', SUMS, [gstr1.b2b.length, ...row(totals.b2b, ['invoiceValue', ...VALUES])]),
    ...named('b2cl', SUMS.slice(0, 4), [gstr1.b2cl.length, ...row(totals.b2cl, ['invoiceValue', 'taxable', 'igst'])]),
    ...named('b2cs', ['rows', ...VALUES], [gstr1.b2cs.length, ...row(totals.b2cs, VALUES)]),
    ...named('hsn', ['rows', ...VALUES, 'all'], [gstr1.hsn.length, ...row(totals.hsn, [...VALUES, 'totalValue'])]),
    // Which bill is in which table, by its value and place in the list.
    ...['b2b', 'b2cl'].flatMap((t) => gstr1[t].map((b, n) => [`${t}:${n}`, paise(b.invoiceValue)])),
    ...gstr1.hsn.map((h, n) => [`hsn:${n}`, paise(h.totalValue)]),
    ...gstr1.b2cs.flatMap((r, n) => named(`b2cs:${n}`, ['inter', 'rate', 'parts', ...VALUES], [Number(r.type === 'Inter-State'), r.taxRate == null ? -1 : exactScaled(r.taxRate, 10000), r.invoices, ...row(r, VALUES)])),
  ];
  const rust = (l) => [
    ...named('all', SUMS, l[0]), ...named('b2b', SUMS, l[1]), ...named('b2cl', SUMS.slice(0, 4), l[2]),
    ...named('b2cs', ['rows', ...VALUES], l[3]), ...named('hsn', ['rows', ...VALUES, 'all'], l[4]),
    ...['b2b', 'b2cl'].flatMap((t, which) => mapped.input.lists[0].filter((_, n) => l[5][n] === which).map((b, n) => [`${t}:${n}`, b[2]])),
    ...l[6].map((v, n) => [`hsn:${n}`, v]),
    ...l.slice(7).flatMap((r, n) => named(`b2cs:${n}`, ['inter', 'rate', 'parts', ...VALUES], [r[0], ...r.slice(2)])),
  ];
  // Each bill is at most half a paisa off what it was before rounding, and so is the total; one bill
  // rounds as its total does. Never half a rupee, and only where the page shows the server's own totals.
  const bills = mapped.input?.lists[0].length;
  const room = bills > 1 ? Math.min((bills + 1) / 2, 49) : 0;
  const rounded = (f, w, r) => f.startsWith('all:') && f !== 'all:bills' && Math.abs(w[f] - r[f]) <= room;
  return compare(core.gstr1, mapped, web, rust, (fields, w, r) => SUMS.slice(1).every((k, n) => w[`all:${k}`] === mapped.totals[n])
    && fields.every((f) => rounded(f, w, r)) && 'gst-bills-rounded');
}

function check(where, tenantId, map, compareWith, deps) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    if (!coreUsable() || !shadowEnabled(tenantId, storage)) return Promise.resolve({ status: 'off' });
    const mapped = map(); // copied now
    return runShadow(where, storage, deps, mapped.input || mapped, (core) => compareWith(core, mapped)); // kept: numbers only
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}

/** Fire and forget: the GSTR-3B report has all four reads and its figures (`page`). */
export function shadowGstr3b(tenantId, outward, inward, gstr1, setoff, page, deps = {}) {
  return check('gstr-3b', tenantId, () => toCoreGstr3b(outward, inward, gstr1, setoff), (core, mapped) => compareGstr3b(core, mapped, page), deps);
}

/** Fire and forget: the GSTR-1 report has its read (`raw`), its rows and its totals. */
export function shadowGstr1(tenantId, raw, gstr1, totals, deps = {}) {
  return check('gstr-1', tenantId, () => toCoreGstr1(raw), (core, mapped) => compareGstr1(core, mapped, gstr1, totals), deps);
}
