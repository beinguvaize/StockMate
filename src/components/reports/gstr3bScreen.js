/**
 * GSTR-3B screen (web redesign, approved 7 Dec): plain helpers for the page,
 * kept apart so they can be tested without a DOM. Nothing here works a tax
 * figure out: the sum at the top is the server's set-off (get_gstr3b_setoff),
 * the section figures are totals of the rows each section already shows.
 */
import { round2, formatINR } from '../../utils/financialCalculations';
import { periodLabel } from '../../pages/purchases/lib/gstReminderList';

const MONTHS = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];
const YMD = /^(\d{4})-(\d{2})-(\d{2})$/;
const lastDay = (y, m) => new Date(Date.UTC(y, m, 0)).getUTCDate();
const pad = (n) => String(n).padStart(2, '0');

/** Is the period one whole calendar month? Returns { y, m } (m 1-12) or null. */
export function wholeMonth(range = {}) {
  const a = YMD.exec(range.from || '');
  const b = YMD.exec(range.to || '');
  if (!a || !b) return null;
  const [y, m] = [+a[1], +a[2]];
  if (+b[1] !== y || +b[2] !== m || +a[3] !== 1 || +b[3] !== lastDay(y, m)) return null;
  return { y, m };
}

/** Status list "Period": always the dates, "1 Nov – 30 Nov 2026". */
export function periodDates(range = {}) {
  const a = YMD.exec(range.from || '');
  const b = YMD.exec(range.to || '');
  if (!a || !b) return '';
  const d = (x, withYear) => `${+x[3]} ${MONTHS[+x[2] - 1].slice(0, 3)}${withYear ? ` ${x[1]}` : ''}`;
  return `${d(a, a[1] !== b[1])} – ${d(b, true)}`;
}

/** The stepper's label: "November 2026" for a month, else the dates. */
export const stepperLabel = (range = {}) => periodLabel(range.from, range.to);

/** "Net tax to pay for November" for a month, else "for 1 Apr 2026 – 31 Mar 2027". */
export function heroLabel(range = {}) {
  const wm = wholeMonth(range);
  if (wm) return `Net tax to pay for ${MONTHS[wm.m - 1]}`;
  const p = periodLabel(range.from, range.to);
  return p ? `Net tax to pay for ${p}` : 'Net tax to pay';
}

/**
 * The month before (delta -1) or after (+1) the month the period starts in,
 * as a whole month. A period that is not a month steps from its first month.
 */
export function stepMonth(range = {}, delta = 1) {
  const a = YMD.exec(range.from || '');
  if (!a) return null;
  const t = new Date(Date.UTC(+a[1], +a[2] - 1 + delta, 1));
  const y = t.getUTCFullYear();
  const m = t.getUTCMonth() + 1;
  return { from: `${y}-${pad(m)}-01`, to: `${y}-${pad(m)}-${pad(lastDay(y, m))}` };
}

/** The preset whose dates the range is exactly, else '' (custom dates). */
export const presetFor = (presets = [], range = {}) =>
  (presets.find((p) => p.from === range.from && p.to === range.to) || {}).id || '';

/** The "Month" menu's own label: Month for a month, else the preset or Custom dates. */
export function periodMenuLabel(presets = [], range = {}) {
  if (wholeMonth(range)) return 'Month';
  const p = presets.find((x) => x.from === range.from && x.to === range.to);
  return p ? p.label : 'Custom dates';
}

const HEADS = ['igst', 'cgst', 'sgst', 'cess'];
const sumHeads = (o) => round2(HEADS.reduce((a, h) => a + (Number(o?.[h]) || 0), 0));

/**
 * The sum at the top, all from the server set-off: tax on sales (its
 * liability), tax already paid through credit (what the credit paid, by tax
 * head) and the net (cash_total). liability − paid via ITC = cash, per head,
 * so the three always agree. Null while not loaded: never a local sum.
 */
export function heroSum(setoff) {
  if (!setoff?.loaded) return { tax: null, itc: null, net: null };
  return { tax: sumHeads(setoff.liability), itc: sumHeads(setoff.viaItc), net: setoff.cashTotal };
}

const plural = (n, one, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;
const sum = (rows, k) => round2((rows || []).reduce((a, r) => a + (Number(r?.[k]) || 0), 0));

/**
 * The right-hand figure and line of each section row, from the rows that
 * section shows. `null` figure = not loaded yet (or the set-off failed).
 */
export function sectionFigures({ gstr3b, setoff, tieoutRows = [], itcLedgerRows = [] }) {
  const g = gstr3b || {};
  const s31 = (g.section3_1 || []).filter((r) => !r.notRecorded && !r.info);
  const tax31 = round2(sum(s31, 'integratedTax') + sum(s31, 'centralTax') + sum(s31, 'stateTax') + sum(s31, 'cess'));
  const s32 = g.section3_2 || [];
  const places = new Set(s32.map((r) => r.placeOfSupply)).size;
  const c = (g.section4 || [])[2] || {};
  const net4 = round2((c.integratedTax || 0) + (c.centralTax || 0) + (c.stateTax || 0) + (c.cess || 0));
  const loaded = !!setoff?.loaded;
  const tt = tieoutRows.find((r) => r.metric === 'Total Tax');
  return {
    '3_1': { fig: tax31, sub: `tax on ${formatINR(sum(s31, 'taxable'))} taxable` },
    '3_2': { fig: sum(s32, 'igst'), sub: s32.length ? `IGST on ${formatINR(sum(s32, 'taxable'))} · ${plural(places, 'place')}` : 'no rows' },
    '4': { fig: net4, sub: 'net credit available', good: net4 > 0 },
    '6_1': { fig: loaded ? setoff.cashTotal : null, sub: 'paid in cash' },
    ledger: { fig: loaded ? sum(itcLedgerRows, 'closing') : null, sub: 'closing credit' },
    setoff: { fig: loaded ? setoff.cashTotal : null, sub: 'payable in cash' },
    tieout: {
      fig: tt ? tt.variance : 0,
      bad: !!tt && tt.status !== 'MATCHED',
      sub: `variance on total tax · ${tt && tt.status !== 'MATCHED' ? 'Review' : 'Matched'}`,
    },
  };
}

/**
 * GSTR-1 beside GSTR-3B 3.1, a row a figure: GSTR-1's bills less the period's
 * returns against 3.1(a) + (c) (taxable) and 3.1(a) (tax). Under a rupee apart is matched.
 */
export function tieoutRowsOf(gstr3b, gstr1) {
  const a = gstr3b.section3_1?.[0] || {};
  const c = gstr3b.section3_1?.[2] || {};
  const out = { ...a, taxable: (a.taxable || 0) + (c.taxable || 0) };
  const t = gstr1.totals || {};
  const r = gstr1.returns || {};
  const g1 = {
    taxable: (t.taxable || 0) - (r.taxable || 0), igst: (t.igst || 0) - (r.igst || 0),
    cgst: (t.cgst || 0) - (r.cgst || 0), sgst: (t.sgst || 0) - (r.sgst || 0),
  };
  const row = (metric, a, b) => {
    const variance = round2((a || 0) - (b || 0));
    return { metric, gstr1: round2(a || 0), gstr3b: round2(b || 0), variance, status: Math.abs(variance) < 1 ? 'MATCHED' : 'REVIEW' };
  };
  return [
    row('Taxable Value (3.1 a + c)', g1.taxable, out.taxable),
    row('IGST', g1.igst, out.integratedTax),
    row('CGST', g1.cgst, out.centralTax),
    row('SGST / UTGST', g1.sgst, out.stateTax),
    row('Total Tax', (g1.igst || 0) + (g1.cgst || 0) + (g1.sgst || 0),
                     (out.integratedTax || 0) + (out.centralTax || 0) + (out.stateTax || 0)),
  ];
}

/** The total row of 3.1, without its information rows. */
export function outwardTotals(section3_1) {
  const rows = section3_1.filter((r) => !r.notRecorded && !r.info);
  return {
    taxable: round2(rows.reduce((a, r) => a + r.taxable, 0)),
    integratedTax: round2(rows.reduce((a, r) => a + r.integratedTax, 0)),
    centralTax: round2(rows.reduce((a, r) => a + r.centralTax, 0)),
    stateTax: round2(rows.reduce((a, r) => a + r.stateTax, 0)),
    cess: 0,
  };
}

/** The total row of 3.2. */
export const interTotals = (rows) => ({
  taxable: round2(rows.reduce((a, r) => a + r.taxable, 0)),
  igst: round2(rows.reduce((a, r) => a + r.igst, 0)),
});

/** The total row of the credit ledger; `owed` only when a head has any, as its column. */
export const ledgerTotals = (rows, loaded) => ({
  opening:  round2(rows.reduce((a, r) => a + r.opening, 0)),
  availed:  round2(rows.reduce((a, r) => a + r.availed, 0)),
  reversed: round2(rows.reduce((a, r) => a + r.reversed, 0)),
  ...(rows.some((r) => r.owed > 0) ? { owed: round2(rows.reduce((a, r) => a + r.owed, 0)) } : {}),
  utilised: loaded ? round2(rows.reduce((a, r) => a + r.utilised, 0)) : null,
  closing:  loaded ? round2(rows.reduce((a, r) => a + r.closing, 0)) : null,
});

/* ── Print and per-section PDF ─────────────────────────────────────────────── */

const esc = (s) => String(s ?? '').replace(/[&<>"]/g, (ch) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;' }[ch]));

/** A cell as the exports write it: money to 2 places, the rest as is. */
export const fmtCell = (col, v) => ((col.type === 'currency' && v != null && v !== '')
  ? Number(v).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })
  : (v ?? ''));

/** The columns an export writes (the same filter the report view used). */
export const exportColumns = (tab) => (tab?.columns || []).filter((c) => c.key && !String(c.key).startsWith('_'));

/** One section's table as print HTML: head, rows, TOTAL row. */
export function tableHtml(tab) {
  const cols = exportColumns(tab);
  const align = (c) => (c.align === 'right' || c.type === 'currency' ? ' align="right"' : '');
  const head = `<tr>${cols.map((c) => `<th${align(c)}>${esc(c.label || c.key)}</th>`).join('')}</tr>`;
  const body = (tab?.data || []).map((r) =>
    `<tr>${cols.map((c) => `<td${align(c)}>${esc(fmtCell(c, r[c.key]))}</td>`).join('')}</tr>`).join('');
  const total = tab?.totals
    ? `<tr class="total-row">${cols.map((c, i) => `<td${align(c)}>${i === 0 ? 'TOTAL' : esc(fmtCell(c, tab.totals[c.key]))}</td>`).join('')}</tr>`
    : '';
  return `<table><thead>${head}</thead><tbody>${body}${total}</tbody></table>`;
}

/**
 * The whole return for Print: the sum, the status lines, then every section
 * open, in screen order, each with its notes.
 */
export function returnPrintHtml({ label, sum: s, status = [], notes = [], groups = [], foot = '' }) {
  const money = (v) => (v === null || v === undefined ? '—' : formatINR(v));
  const parts = [
    `<h2 style="font-size:14px;margin:6px 0 4px">${esc(label)}: ${esc(money(s?.net))}</h2>`,
    `<p>Tax on your sales ${esc(money(s?.tax))} − Tax already paid on purchases (ITC) ${esc(money(s?.itc))} = Net tax to pay ${esc(money(s?.net))}</p>`,
    status.length ? `<table>${status.map(([k, v]) => `<tr><td>${esc(k)}</td><td align="right">${esc(v)}</td></tr>`).join('')}</table>` : '',
    ...notes.filter(Boolean).map((n) => `<p>${esc(n)}</p>`),
  ];
  for (const g of groups) {
    parts.push(`<h2 style="font-size:13px;margin:18px 0 2px;text-transform:uppercase;letter-spacing:.06em">${esc(g.title)}</h2>`);
    for (const sec of g.sections) {
      parts.push(`<h3 style="font-size:12.5px;margin:12px 0 4px">${esc(sec.title)} · ${esc(sec.no)}</h3>`);
      parts.push(tableHtml(sec.tab));
      for (const n of sec.printNotes || []) if (n) parts.push(`<p style="font-size:10.5px;color:#666">${esc(n)}</p>`);
    }
  }
  if (foot) parts.push(`<p style="margin-top:14px">${esc(foot)}</p>`);
  return parts.join('');
}
