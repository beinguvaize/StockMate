/**
 * The Purchases header figures: what was bought this month and the input tax
 * credit on it.
 * ==========================================================================
 *
 * Moved here from the page unchanged, with one exception the owner allowed
 * (display only): "this month" is the SHOP's month, from `today` in the
 * shop's time zone (todayISOInAppTZ). It used to be the UTC month, so for the
 * first five and a half hours of the 1st in India the header still showed the
 * month before.
 *
 * ITC is get_gstr3b_inward's, never worked out here (fixed 7 Dec 2026): it
 * used to be each product's current taxRate applied to the line total, which
 * ignored the GST each bill actually saved, so a bill with GST on an item
 * with no product rate showed Rs 0 while the GSTR-3B report showed the
 * credit. Now the tile is the report's claimable figure for the month
 * (itc: igst + cgst + sgst + cess, returns reversed) and its "pending" line
 * is the report's no_gstin tax. Until that answer is in (loading, failed, or
 * an older server), the figures are null: shown as a dash, never a guess.
 */

/**
 * @param {object} args
 * @param {Array} args.purchases  purchase rows (lines)
 * @param {Array} args.suppliers
 * @param {Array} args.products
 * @param {(row) => number} args.dueOf  what a row still owes (src/lib/bills.js)
 * @param {string} args.today  'YYYY-MM-DD' in the shop's time zone
 * @param {object|null} [args.inward]  get_gstr3b_inward's answer for this month
 */
export function monthSummary({ purchases = [], dueOf, today, inward = null }) {
  const ym = String(today || '').slice(0, 7);

  let month = 0, payable = 0;
  (purchases || []).forEach((p) => {
    payable += dueOf ? dueOf(p) : 0;
    if (String(p.date || '').slice(0, 7) !== ym) return;
    month += Number(p.total_amount) || 0;
  });

  const n = (v) => Number(v) || 0;
  const r2 = (v) => Math.round(v * 100) / 100;
  const i = inward && inward.itc ? inward : null;
  const noGstin = i?.no_gstin || {};
  return {
    month, count: (purchases || []).length, payable,
    itc: i ? r2(n(i.itc.igst) + n(i.itc.cgst) + n(i.itc.sgst) + n(i.itc.cess)) : null,
    itcUnverified: i ? r2(n(noGstin.tax)) : null,
    missingGstinCount: i ? n(noGstin.bills) : 0,
    missingGstinSuppliers: i && Array.isArray(noGstin.suppliers) ? noGstin.suppliers.length : 0,
    monthStart: `${ym}-01`,
    monthEnd: monthEnd(ym),
  };
}

/** The last day of 'YYYY-MM', as 'YYYY-MM-DD'. */
export function monthEnd(ym) {
  const [y, m] = String(ym || '').split('-').map(Number);
  if (!y || !m) return '';
  const d = new Date(Date.UTC(y, m, 0));
  return d.toISOString().slice(0, 10);
}
