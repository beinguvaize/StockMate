/**
 * gstReporting.js
 * ---------------
 * Utilities for building GSTR-1 and GSTR-3B returns from operational data.
 * India-specific: CGST + SGST (intra-state) vs IGST (inter-state).
 */

import { round2, formatINR } from './financialCalculations';

// Indian state codes (GST state codes per GST Act)
export const STATE_CODES = {
  'JAMMU AND KASHMIR': '01', 'HIMACHAL PRADESH': '02', 'PUNJAB': '03',
  'CHANDIGARH': '04', 'UTTARAKHAND': '05', 'HARYANA': '06', 'DELHI': '07',
  'RAJASTHAN': '08', 'UTTAR PRADESH': '09', 'BIHAR': '10', 'SIKKIM': '11',
  'ARUNACHAL PRADESH': '12', 'NAGALAND': '13', 'MANIPUR': '14',
  'MIZORAM': '15', 'TRIPURA': '16', 'MEGHALAYA': '17', 'ASSAM': '18',
  'WEST BENGAL': '19', 'JHARKHAND': '20', 'ODISHA': '21',
  'CHHATTISGARH': '22', 'MADHYA PRADESH': '23', 'GUJARAT': '24',
  'DAMAN AND DIU': '25', 'DADRA AND NAGAR HAVELI': '26', 'MAHARASHTRA': '27',
  'ANDHRA PRADESH': '28', 'KARNATAKA': '29', 'GOA': '30', 'LAKSHADWEEP': '31',
  'KERALA': '32', 'TAMIL NADU': '33', 'PUDUCHERRY': '34',
  'ANDAMAN AND NICOBAR ISLANDS': '35', 'TELANGANA': '36',
  'ANDHRA PRADESH (NEW)': '37', 'LADAKH': '38',
};

// Standard GST slabs in India
export const GST_RATES = [0, 5, 12, 18, 28];

// B2CL threshold — inter-state sales > ₹2.5L to unregistered go into B2CL section
export const B2CL_THRESHOLD = 250000;

// ---- Helpers ----

export const getStateCode = (state = '') => {
  const key = String(state || '').trim().toUpperCase();
  return STATE_CODES[key] || '';
};

export const isInterstate = (businessState = '', clientState = '') => {
  if (!clientState) return false;
  return String(businessState || '').trim().toLowerCase() !==
         String(clientState || '').trim().toLowerCase();
};

// Is a GSTIN present and valid-looking (15 chars: 2 state + 10 PAN + 1 entity + 1 Z + 1 check)
export const hasValidGSTIN = (gstin) => {
  if (!gstin) return false;
  const v = String(gstin).trim().toUpperCase().replace(/\s/g, '');
  return /^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z]{1}[0-9A-Z]{1}Z[0-9A-Z]{1}$/.test(v);
};

// Extract state code from GSTIN (first 2 digits)
export const stateFromGSTIN = (gstin) => {
  if (!gstin) return '';
  return String(gstin).trim().substring(0, 2);
};

// ---- Saved tax rates ----
// A rate is RECORDED only when the bill line carries one (0 is a real rate).
// A missing rate is never read as 18%: the reports used to, which filed a
// guess as if it were the books. Unrecorded lines are counted separately and
// shown as "rate not recorded" so the owner can see and fix them.
export const recordedRate = (...candidates) => {
  for (const raw of candidates) {
    if (raw === undefined || raw === null || raw === '') continue;
    const n = Number(raw);
    if (Number.isFinite(n) && n >= 0) return n;
  }
  return null;
};

// ---- GSTR-1, from the server ----
/**
 * GSTR-1 is get_gstr1_outward's, never worked out here: one entry per bill,
 * with the GST that bill charged (formal invoice, else the bill's saved tax,
 * else its lines), the same rule as GSTR-3B 3.1, so the two tie. The
 * automatic "INV-<sale>" copies are never read as the bill. This only
 * reshapes that answer into the B2B / B2CL / B2CS / HSN / docs rows the
 * screen and the exports read.
 *
 * `g` is the function's JSON, or null while it loads or after it failed (the
 * screen shows the failure; every figure here is then zero).
 */
export const gstr1FromServer = (g) => {
  const m2r = (v) => round2(Number(v) || 0);
  const bills = Array.isArray(g?.bills) ? g.bills : [];
  const rateOf = (v) => (v === null || v === undefined || v === '' ? null : Number(v));
  const rowsOf = (b) => (Array.isArray(b.rates) ? b.rates : []).map((r) => ({
    taxRate: rateOf(r.rate), taxable: m2r(r.taxable), cgst: m2r(r.cgst), sgst: m2r(r.sgst), igst: m2r(r.igst), cess: 0,
  }));
  // One bill's single rate, or null when it has several or none recorded.
  // Never defaulted to 18%: a null shows as "Mixed" / "Not recorded".
  const oneRate = (rows) => (rows.length === 1 ? rows[0].taxRate : null);

  const b2b = [];
  const b2cl = [];
  const b2csMap = {};
  bills.forEach((b) => {
    const rows = rowsOf(b);
    const label = b.place_of_supply || '';
    const code = getStateCode(label);
    const placeOfSupply = label ? `${code} - ${label}` : '';
    const base = {
      invoiceNo: b.invoice_no, date: b.date, invoiceValue: m2r(b.value), placeOfSupply,
      taxRate: oneRate(rows), rates: rows, taxable: m2r(b.taxable),
    };
    if (b.b2b) {
      b2b.push({ gstin: b.gstin, ...base, reverseCharge: 'N', invoiceType: 'Regular',
        cgst: m2r(b.cgst), sgst: m2r(b.sgst), igst: m2r(b.igst) });
    } else if (b.inter && m2r(b.value) > B2CL_THRESHOLD) {
      b2cl.push({ ...base, igst: m2r(b.igst), cess: 0 });
    } else {
      rows.forEach((r) => {
        const key = `${b.inter ? code || label : 'INTRA'}|${r.taxRate ?? 'NR'}`;
        if (!b2csMap[key]) {
          b2csMap[key] = {
            type: b.inter ? 'Inter-State' : 'Intra-State',
            stateCode: b.inter ? code : '',
            state: b.inter ? label : 'Within State',
            placeOfSupply: b.inter ? placeOfSupply : 'Within State',
            taxRate: r.taxRate, taxable: 0, cgst: 0, sgst: 0, igst: 0, invoices: 0,
          };
        }
        const t = b2csMap[key];
        t.taxable += r.taxable; t.cgst += r.cgst; t.sgst += r.sgst; t.igst += r.igst; t.invoices += 1;
      });
    }
  });
  const b2cs = Object.values(b2csMap).map((r) => ({
    ...r, taxable: round2(r.taxable), cgst: round2(r.cgst), sgst: round2(r.sgst), igst: round2(r.igst),
  }));

  const hsn = (Array.isArray(g?.hsn) ? g.hsn : []).map((h) => {
    const taxable = m2r(h.taxable), cgst = m2r(h.cgst), sgst = m2r(h.sgst), igst = m2r(h.igst);
    return {
      hsn: h.hsn, description: h.description || '', uqc: h.uqc || 'NOS', taxRate: rateOf(h.rate),
      qty: Number(h.qty) || 0, taxable, cgst, sgst, igst, totalValue: round2(taxable + cgst + sgst + igst),
    };
  });

  const t = g?.totals || {};
  const docs = [{
    natureOfDoc: 'Invoices for outward supply',
    from: bills[0]?.invoice_no || '—',
    to: bills[bills.length - 1]?.invoice_no || '—',
    total: bills.length, cancelled: 0, net: bills.length,
  }];
  const totals = {
    taxable: m2r(t.taxable), cgst: m2r(t.cgst), sgst: m2r(t.sgst), igst: m2r(t.igst), cess: 0,
    invoiceValue: m2r(t.value), invoiceCount: Number(t.bills) || bills.length,
  };

  // Bills whose GST the books cannot read: counted, outside every table.
  const unk = g?.gstr3b?.unknown || {};
  const sets = [unk.rate_not_recorded, unk.no_lines_no_tax, unk.gst_above_bill].filter(Boolean);
  const notRecorded = {
    bills: sets.reduce((a, s) => a + (Number(s.bills) || 0), 0),
    value: round2(sets.reduce((a, s) => a + (Number(s.value) || 0), 0)),
    // Bills whose GST is filed but cannot be split by rate.
    invoicesWithoutRate: bills.filter((b) => rowsOf(b).some((r) => r.taxRate === null)).length,
  };
  const rt = g?.returns || {};
  const returns = {
    count: Number(rt.count) || 0, value: m2r(rt.value), taxable: m2r(rt.taxable),
    igst: m2r(rt.igst), cgst: m2r(rt.cgst), sgst: m2r(rt.sgst), tax: m2r(rt.tax),
  };
  const note = returns.count > 0
    ? `${plural(returns.count, 'return')} in this period (${formatINR(returns.value)}, GST ${formatINR(returns.tax)}) ${returns.count === 1 ? 'is' : 'are'} not in the tables above; GSTR-3B 3.1 nets ${returns.count === 1 ? 'it' : 'them'}.`
    : '';

  return { b2b, b2cl, b2cs, hsn, docs, totals, notRecorded, returns, note };
};

/** "18%", "Mixed" (several rates on one bill) or "Not recorded". */
export const rateLabel = (rate, rates) => {
  if (rate !== null && rate !== undefined) return `${rate}%`;
  const known = (rates || []).filter((r) => r.taxRate !== null && r.taxRate !== undefined);
  return known.length > 1 ? 'Mixed' : 'Not recorded';
};

// Portal item rows for one invoice: one per saved rate. A part with no saved
// rate is left out (the portal needs a rate) and is flagged on screen instead.
const portalItems = (inv, withCs) => {
  const rated = (inv.rates || []).filter((r) => r.taxRate !== null && r.taxRate !== undefined);
  return rated.map((r, i) => ({
    num: i + 1,
    itm_det: withCs
      ? { txval: round2(r.taxable), rt: r.taxRate, camt: round2(r.cgst), samt: round2(r.sgst), iamt: round2(r.igst), csamt: round2(r.cess || 0) }
      : { txval: round2(r.taxable), rt: r.taxRate, iamt: round2(r.igst), csamt: round2(r.cess || 0) },
  }));
};

// ---- GSTR-1 Portal JSON export ----
/**
 * Converts buildGSTR1() output to the official GST Portal JSON schema.
 * The resulting file can be uploaded at https://gst.gov.in → Returns → GSTR-1.
 *
 * @param {object} gstr1       - Output of buildGSTR1()
 * @param {object} opts
 * @param {string} opts.gstin  - Taxpayer GSTIN (15 chars)
 * @param {string} opts.fp     - Filing period "MMYYYY" e.g. "042025"
 */
export const buildGSTR1PortalJSON = (gstr1, { gstin = '', fp = '' } = {}) => {
  const fmtDate = (d) => {
    if (!d) return '';
    // Accept ISO (2025-04-01) → DD-MM-YYYY
    const [y, m, day] = d.split('T')[0].split('-');
    return day ? `${day}-${m}-${y}` : d;
  };

  // B2B — group invoices by GSTIN (ctin)
  const b2bMap = {};
  gstr1.b2b.forEach((inv, idx) => {
    if (!b2bMap[inv.gstin]) b2bMap[inv.gstin] = { ctin: inv.gstin, inv: [] };
    b2bMap[inv.gstin].inv.push({
      inum: inv.invoiceNo,
      idt:  fmtDate(inv.date),
      val:  round2(inv.invoiceValue),
      pos:  (inv.placeOfSupply || '').split(' ')[0], // extract state code
      rchrg: inv.reverseCharge || 'N',
      inv_typ: 'R',
      itms: portalItems(inv, true),
    });
  });

  // B2CL
  const b2cl = gstr1.b2cl.map((inv) => ({
    pos: (inv.placeOfSupply || '').split(' ')[0],
    inv: [
      {
        inum: inv.invoiceNo,
        idt:  fmtDate(inv.date),
        val:  round2(inv.invoiceValue),
        itms: portalItems(inv, false),
      },
    ],
  }));

  // B2CS
  const b2cs = gstr1.b2cs.filter((r) => r.taxRate !== null && r.taxRate !== undefined).map((r) => ({
    sply_ty: r.type === 'Inter-State' ? 'INTER' : 'INTRA',
    pos:     r.stateCode || '',
    typ:     'OE',
    rt:      r.taxRate,
    txval:   round2(r.taxable),
    iamt:    round2(r.igst),
    camt:    round2(r.cgst),
    samt:    round2(r.sgst),
    csamt:   0,
  }));

  // HSN Summary (section 12)
  const hsnData = gstr1.hsn.map((h, idx) => ({
    num:    idx + 1,
    hsn_sc: h.hsn,
    desc:   h.description || '',
    uqc:    h.uqc || 'NOS',
    qty:    round2(h.qty),
    val:    round2(h.totalValue),
    txval:  round2(h.taxable),
    iamt:   round2(h.igst),
    camt:   round2(h.cgst),
    samt:   round2(h.sgst),
    csamt:  0,
  }));

  // Doc issue (section 13)
  const docDet = gstr1.docs.map((d, idx) => ({
    doc_num: idx + 1,
    docs: [
      {
        num:       1,
        from:      d.from || '',
        to:        d.to   || '',
        totnum:    d.total || 0,
        cancel:    d.cancelled || 0,
        net_issue: d.net || 0,
      },
    ],
  }));

  return {
    gstin,
    fp,
    gt:     round2(gstr1.totals.invoiceValue),
    cur_gt: round2(gstr1.totals.invoiceValue),
    b2b:    Object.values(b2bMap),
    b2cl,
    b2cs,
    hsn:    { data: hsnData },
    doc_issue: { doc_det: docDet },
  };
};

/**
 * Trigger browser download of a JSON blob.
 */
export const downloadGSTR1JSON = (gstr1, { gstin, fp, filename } = {}) => {
  const payload = buildGSTR1PortalJSON(gstr1, { gstin, fp });
  const blob = new Blob([JSON.stringify(payload, null, 2)], { type: 'application/json' });
  const url  = URL.createObjectURL(blob);
  const a    = document.createElement('a');
  a.href     = url;
  a.download = filename || `GSTR1_${gstin}_${fp}.json`;
  document.body.appendChild(a);
  a.click();
  document.body.removeChild(a);
  setTimeout(() => URL.revokeObjectURL(url), 3000);
};

// ---- Tax on one purchase bill, as saved ----
/**
 * The GST on a purchase, from what the bill saved and nothing else:
 *   1. saved CGST / SGST / IGST amounts, as they are;
 *   2. else a saved total tax, split by `interstate`;
 *   3. else a saved rate, backed out of the bill total (which includes GST);
 *   4. else NOT RECORDED: no tax is claimed, the bill is counted separately.
 * process_purchase saves (1) on every line entered with a rate since
 * 20261201; older lines have nothing and land in (4). The screens used to
 * assume 18% here.
 *
 * `itcEligible` is the line's saved itc_eligible: false when the server
 * decided no credit (composition or unregistered shop, supplier without a
 * GSTIN), null when the line predates the column.
 */
export const purchaseTax = (p, { interstate = false } = {}) => {
  const gross = Number(p.total_amount ?? p.amount) || 0;
  const num = (v) => (v === undefined || v === null || v === '' ? null : Number(v));
  const c = num(p.cgst_amount ?? p.cgst), sg = num(p.sgst_amount ?? p.sgst), ig = num(p.igst_amount ?? p.igst);
  const rate = recordedRate(p.tax_rate, p.taxRate, p.gst_rate);
  const savedTax = num(p.tax_amount ?? p.tax);
  const out = (recorded, cgst, sgst, igst) => {
    const tax = cgst + sgst + igst;
    const taxable = recorded ? (num(p.taxable_amount) ?? gross - tax) : gross;
    return {
      recorded, taxRate: rate, gross: round2(gross), taxable: round2(taxable),
      cgst: round2(cgst), sgst: round2(sgst), igst: round2(igst), tax: round2(tax),
      itcEligible: p.itc_eligible === true ? true : p.itc_eligible === false ? false : null,
    };
  };
  if ([c, sg, ig].some((v) => v !== null && Number.isFinite(v))) return out(true, c || 0, sg || 0, ig || 0);
  if (savedTax !== null && Number.isFinite(savedTax)) {
    return interstate ? out(true, 0, 0, savedTax) : out(true, savedTax / 2, savedTax / 2, 0);
  }
  if (rate !== null) {
    const tax = gross - gross / (1 + rate / 100);
    return interstate ? out(true, 0, 0, tax) : out(true, tax / 2, tax / 2, 0);
  }
  return out(false, 0, 0, 0);
};

// ---- GSTR-3B outward side, from the server ----
/**
 * The outward side of GSTR-3B is get_gstr3b_outward's, never worked out here:
 * each bill's GST is what it charged (formal invoice, saved bill tax, else the
 * ledger's sale_gst_amount), returns are netted, and anything the books cannot
 * tell is counted rather than guessed. This only reshapes that answer into the
 * rows the screen, the exports and the set-off already read.
 *
 * `o` is the function's JSON, or null while it loads or after it failed (the
 * screen shows the failure; the figures here are then zero).
 */
const m2 = (v) => round2(Number(v) || 0);
const plural = (n, word) => `${n} ${word}${n === 1 ? '' : 's'}`;
const ZERO = { taxable: 0, igst: 0, cgst: 0, sgst: 0, cess: 0 };

export const outwardFromServer = (o) => {
  const s31 = o?.section3_1 || {};
  const head = (k) => ({ ...ZERO, ...Object.fromEntries(Object.entries(s31[k] || {}).map(([key, v]) => [key, m2(v)])) });
  const a = head('a');
  const row = (label, h) => ({ row: label, taxable: h.taxable, integratedTax: h.igst, centralTax: h.cgst, stateTax: h.sgst, cess: h.cess });

  const saved = o?.saved_tax_no_rate || {};
  const savedBills = Number(saved.bills) || 0;
  const unk = o?.unknown || {};
  // "Rate not recorded": a line that saved no rate, or a bill with no lines
  // and no saved tax. Neither is in 3.1(a), and no tax is guessed for them.
  const nrBills = (Number(unk.rate_not_recorded?.bills) || 0) + (Number(unk.no_lines_no_tax?.bills) || 0);
  const nrValue = round2(m2(unk.rate_not_recorded?.value) + m2(unk.no_lines_no_tax?.value));

  const section3_1 = [
    row('(a) Outward taxable supplies', a),
    row('(b) Outward taxable supplies (zero rated)', head('b')),
    row('(c) Other outward supplies (Nil rated, exempted)', head('c')),
    row('(d) Inward supplies liable to reverse charge', head('d')),
    row('(e) Non-GST outward supplies', head('e')),
    // Not a return row: how much of (a) came from bills with no saved rate
    // but a saved tax amount. Already inside (a); shown so it is visible.
    ...(savedBills > 0 ? [{
      row: `In (a) from saved bill tax, no rate: ${plural(savedBills, 'bill')}`,
      taxable: m2(saved.taxable), integratedTax: m2(saved.igst), centralTax: m2(saved.cgst), stateTax: m2(saved.sgst), cess: 0,
      info: true, savedTaxIncluded: true, bills: savedBills,
    }] : []),
    // Not a return row: bills whose GST cannot be read. NOT in 3.1(a).
    ...(nrBills > 0 ? [{
      row: `Rate not recorded: ${plural(nrBills, 'bill')}, not in 3.1(a)`,
      taxable: nrValue, integratedTax: 0, centralTax: 0, stateTax: 0, cess: 0,
      notRecorded: true, bills: nrBills,
    }] : []),
  ];

  const section3_2 = (o?.section3_2 || []).map((r) => ({
    recipientType: 'Unregistered',
    placeOfSupply: r.place_of_supply || 'Unknown',
    taxable: m2(r.taxable),
    igst: m2(r.igst),
  }));

  // One plain line for what the figures above leave out or work out.
  const c = o?.counts || {};
  const derived = Number(c.bills_derived) || 0;
  const above = Number(unk.gst_above_bill?.bills) || 0;
  const cess = Number(c.cess_not_counted) || 0;
  const noGst = o?.no_gst_shop || {};
  const noGstBills = Number(noGst.bills) || 0;
  const parts = [];
  if (noGstBills > 0) parts.push(`This shop is set to charge no GST: ${plural(noGstBills, 'bill')} (${formatINR(m2(noGst.value))}) are not in 3.1.`);
  if (derived > 0) parts.push(`GST on ${plural(derived, 'bill')} is worked out from each line's saved rate; the bill saved no GST amount.`);
  if (above > 0) parts.push(`${plural(above, 'bill')} (${formatINR(m2(unk.gst_above_bill?.value))}) left out: the GST on their lines is more than the bill.`);
  if (cess > 0) parts.push(`Cess is not counted on ${plural(cess, 'bill')} with a cess rate.`);

  return {
    section3_1,
    section3_2,
    taxableSupplies: { taxable: a.taxable, igst: a.igst, cgst: a.cgst, sgst: a.sgst, cess: a.cess },
    invoiceCount: Number(c.bills) || 0,
    notRecorded: {
      bills: nrBills,
      value: nrValue,
      savedTaxIncluded: { bills: savedBills, taxable: m2(saved.taxable), tax: m2(saved.tax) },
    },
    note: parts.join(' '),
  };
};

// ---- GSTR-3B builder ----
/**
 * The input side of GSTR-3B is get_gstr3b_inward's, never worked out here:
 * each purchase line's GST as the bill saved it, returns reversed, and a
 * purchase with no GST saved counted rather than taxed at a guessed rate.
 * This only reshapes that answer into the section 4 rows.
 *
 * `i` is the function's JSON, or null while it loads or after it failed.
 */
export const inwardFromServer = (i) => {
  const itc = i?.itc || {};
  const inel = i?.ineligible || {};
  const nr = i?.not_recorded || {};
  const rt = i?.returns || {};
  const noGstin = i?.no_gstin || {};
  const noBill = i?.no_bill_no || {};
  const itcByType = { integratedTax: m2(itc.igst), centralTax: m2(itc.cgst), stateTax: m2(itc.sgst), cess: m2(itc.cess) };
  const ineligibleByType = { integratedTax: m2(inel.igst), centralTax: m2(inel.cgst), stateTax: m2(inel.sgst) };
  const notRecorded = { bills: Number(nr.bills) || 0, value: m2(nr.value) };
  const parts = [];
  const retTax = m2((Number(rt.igst) || 0) + (Number(rt.cgst) || 0) + (Number(rt.sgst) || 0));
  if (Number(rt.netted) > 0) parts.push(`${plural(Number(rt.netted), 'purchase return')} in this period take ${formatINR(retTax)} off the ITC above.`);
  if (Number(rt.not_netted) > 0) parts.push(`${plural(Number(rt.not_netted), 'purchase return')} (${formatINR(m2(rt.not_netted_value))}) returned bills with no GST saved, so nothing is taken off for them.`);
  // No GSTIN and no bill number are section 4 reminder lines now (board
  // wpgst-07), each opening the bills or supplier behind it.
  const keys = (v) => (Array.isArray(v) ? v.map(String) : []);
  const before = i?.itc_before_returns || null;
  const itcGrossByType = before
    ? { integratedTax: m2(before.igst), centralTax: m2(before.cgst), stateTax: m2(before.sgst), cess: m2(itc.cess) }
    : { ...itcByType };
  const reversedByType = {
    integratedTax: m2(itcGrossByType.integratedTax - itcByType.integratedTax),
    centralTax: m2(itcGrossByType.centralTax - itcByType.centralTax),
    stateTax: m2(itcGrossByType.stateTax - itcByType.stateTax),
  };
  return {
    itcGrossByType,
    reversedByType,
    recordedBills: Number(i?.recorded?.bills) || 0,
    reminders: {
      notRecorded: { bills: notRecorded.bills, value: notRecorded.value, billKeys: keys(nr.bill_keys) },
      noGstin: {
        bills: Number(noGstin.bills) || 0, tax: m2(noGstin.tax),
        suppliers: Array.isArray(noGstin.suppliers) ? noGstin.suppliers.map((x) => ({ id: x.id, name: x.name, bills: Number(x.bills) || 0, tax: m2(x.tax) })) : [],
      },
      noBillNo: { bills: Number(noBill.bills) || 0, tax: m2(noBill.tax), billKeys: keys(noBill.bill_keys) },
    },
    itcByType,
    ineligibleByType,
    ineligibleITC: m2(ineligibleByType.integratedTax + ineligibleByType.centralTax + ineligibleByType.stateTax),
    notRecorded,
    note: parts.join(' '),
  };
};

/**
 * The credit set-off is get_gstr3b_setoff's (gst_setoff on the server:
 * Sec 49(5) with Rule 88A), never worked out here. Per head, as the server
 * named it:
 *   liability    3.1(a) tax (a reversal above the credit added, a head below
 *                zero taken as nothing)
 *   viaItc       tax paid through credit, by the tax it paid (6.1)
 *   itcUsed      credit used, by the credit it came out of
 *   cash         tax to pay in cash
 *   itcClosing   credit carried forward
 * `s` is the function's JSON, or null while it loads or after it failed: then
 * every figure is null, so nothing can show a sum of its own.
 */
const HEADS = ['igst', 'cgst', 'sgst', 'cess'];
const byHead = (o) => Object.fromEntries(HEADS.map((h) => [h, m2(o?.[h])]));
export const setoffFromServer = (s) => {
  if (!s || typeof s !== 'object' || !s.cash) {
    return { loaded: false, liability: null, viaItc: null, itcUsed: null, cash: null, itcClosing: null, reversalOwed: null, cashTotal: null, leftoverTotal: null };
  }
  return {
    loaded: true,
    liability: byHead(s.liability),
    viaItc: byHead(s.paid_via_itc),
    itcUsed: byHead(s.itc_used),
    cash: byHead(s.cash),
    itcClosing: byHead(s.leftover),
    reversalOwed: byHead(s.reversal_owed),
    cashTotal: m2(s.cash_total),
    leftoverTotal: m2(s.leftover_total),
  };
};

/**
 * GSTR-3B is a summary return. The outward side is get_gstr3b_outward's
 * (outwardFromServer); ITC is get_gstr3b_inward's (inwardFromServer); the
 * set-off and the net tax to pay are get_gstr3b_setoff's (setoffFromServer).
 * The phone reads the same functions.
 */
// ITC ledger, like the electronic credit ledger, per credit head:
// Opening + Availed - Reversed + Owed - Utilised = Closing. Opening is 0 (no prior
// period balance is carried yet). "Utilised" is the server's itc_used: the
// credit that came OUT of this head (IGST credit paying CGST counts under
// IGST). "Owed" is the server's reversal_owed: when more credit is reversed
// than was claimed in a head, the excess is added to that head's tax and is
// not carried as credit below 0. Closing is the server's leftover. Before the
// server set-off has loaded (or when it failed) Owed, Utilised and Closing are
// null, shown as a dash; nothing is worked out locally in their place.
export const buildItcLedger = (gstr3b) => {
  const A = gstr3b?.section4?.[0] || {};
  const B = gstr3b?.section4?.[1] || {};
  const setoff = gstr3b?.setoff || {};
  const heads = [
    { head: 'Integrated Tax (IGST)', k: 'integratedTax', uk: 'igst' },
    { head: 'Central Tax (CGST)',    k: 'centralTax',    uk: 'cgst' },
    { head: 'State/UT Tax (SGST)',   k: 'stateTax',      uk: 'sgst' },
    { head: 'Cess',                  k: 'cess',          uk: 'cess' },
  ];
  return heads.map(({ head, k, uk }) => {
    const opening = 0;
    const availed = round2(A[k] || 0);
    const reversed = round2(B[k] || 0);
    const utilised = setoff.loaded ? round2(setoff.itcUsed?.[uk] || 0) : null;
    const owed = setoff.loaded ? round2(setoff.reversalOwed?.[uk] || 0) : null;
    const closing = setoff.loaded ? round2(setoff.itcClosing?.[uk] || 0) : null;
    return { head, key: uk, opening, availed, reversed, owed, utilised, closing };
  });
};

export const buildGSTR3B = (outward = null, inward = null, setoffRaw = null) => {
  const out = outwardFromServer(outward);
  const taxableSupplies = out.taxableSupplies;
  const inw = inwardFromServer(inward);
  const { itcByType, ineligibleByType, ineligibleITC, itcGrossByType, reversedByType } = inw;
  const itcNotRecorded = inw.notRecorded;
  const setoff = setoffFromServer(setoffRaw);

  // Total tax liability (gross, before ITC)
  const grossTax = round2(taxableSupplies.cgst + taxableSupplies.sgst + taxableSupplies.igst);
  const totalITC = round2(itcByType.centralTax + itcByType.stateTax + itcByType.integratedTax);
  // The server's; null until it has loaded (the screen shows why, not a sum).
  const netTaxDue = setoff.loaded ? setoff.cashTotal : null;
  // 6.1: the tax, the part credit pays, the part paid in cash, per head.
  const row61 = (row, h) => (setoff.loaded
    ? { row, taxPayable: setoff.liability[h], paidThroughITC: setoff.viaItc[h], paidInCash: setoff.cash[h] }
    : { row, taxPayable: null, paidThroughITC: null, paidInCash: null });

  return {
    section3_1: out.section3_1,
    section3_2: out.section3_2,
    // Section 4 — ITC
    // Indices stay A, B, C, D: the ITC ledger, set-off and exports read
    // [0] gross, [1] reversed, [2] net. A is before purchase returns, B the
    // returns, so A - B = C = the server's ITC.
    section4: [
      { row: '(A)(5) All other ITC', sub: 'From GST-registered suppliers, as each bill saved it', integratedTax: itcGrossByType.integratedTax, centralTax: itcGrossByType.centralTax, stateTax: itcGrossByType.stateTax, cess: 0 },
      { row: '(B) ITC reversed', sub: 'Purchase returns in the period', integratedTax: reversedByType.integratedTax, centralTax: reversedByType.centralTax, stateTax: reversedByType.stateTax, cess: 0 },
      { row: '(C) Net ITC available', integratedTax: itcByType.integratedTax, centralTax: itcByType.centralTax, stateTax: itcByType.stateTax, cess: 0, net: true },
      { row: '(D) Not claimable', sub: 'Supplier with no GSTIN saved, or the shop not on regular GST', integratedTax: round2(ineligibleByType.integratedTax), centralTax: round2(ineligibleByType.centralTax), stateTax: round2(ineligibleByType.stateTax), cess: 0 },
    ],
    // Section 4 reminder lines (board wpgst-07), with the bills behind them.
    inwardReminders: inw.reminders,
    inwardRecordedBills: inw.recordedBills,
    // Section 5 — exempt/nil
    section5: [
      { row: 'From a supplier under composition scheme, Exempt, Nil rated', interstate: 0, intrastate: 0 },
      { row: 'Non-GST supply', interstate: 0, intrastate: 0 },
    ],
    // Section 6.1 — Tax payable
    section6_1: [
      row61('Integrated Tax', 'igst'),
      row61('Central Tax', 'cgst'),
      row61('State/UT Tax', 'sgst'),
      row61('Cess', 'cess'),
    ],
    setoff,
    summary: {
      grossTax,
      totalITC,
      ineligibleITC, // input tax on unregistered-supplier purchases — not claimable
      netTaxDue,
      creditCarriedForward: setoff.loaded ? setoff.leftoverTotal : null,
      totalTurnover: taxableSupplies.taxable,
      invoiceCount: out.invoiceCount,
    },
    // Counted, never taxed at a guess.
    notRecorded: { sales: out.notRecorded, purchases: itcNotRecorded },
    outwardNote: out.note,
    inwardNote: inw.note,
  };
};

// ─────────────────────────────────────────────────────────────────────────────
// GSTR-2B reconciliation — parse the portal's auto-drafted 2B (JSON download)
// and reconcile it against the purchase register at supplier (GSTIN) level.
// (Invoice-level needs a supplier bill-number on purchases — not stored yet.)
// ─────────────────────────────────────────────────────────────────────────────
export const parseGSTR2B = (raw) => {
  let json;
  try { json = typeof raw === 'string' ? JSON.parse(raw) : raw; }
  catch { return { byGstin: {}, count: 0, error: 'File is not valid JSON. Download the GSTR-2B JSON from the GST portal.' }; }

  // The portal nests B2B under data.docdata.b2b; tolerate a few shapes.
  const b2b = json?.data?.docdata?.b2b || json?.docdata?.b2b || json?.b2b || [];
  if (!Array.isArray(b2b)) return { byGstin: {}, count: 0, error: 'No B2B section found in this file.' };

  const byGstin = {};
  const invoices = [];   // flat invoice-level list for invoice-by-invoice match
  for (const sup of b2b) {
    const gstin = String(sup.ctin || sup.gstin || '').trim().toUpperCase();
    if (!gstin) continue;
    const supplierName = sup.trdnm || sup.trade_name || '';
    if (!byGstin[gstin]) byGstin[gstin] = { gstin, supplierName, taxable: 0, igst: 0, cgst: 0, sgst: 0, cess: 0, total: 0, invoices: 0 };
    const r = byGstin[gstin];
    const invs = sup.inv || sup.invoices || [];
    for (const inv of invs) {
      let txv = 0, ig = 0, cg = 0, sg = 0, cs = 0;
      const items = inv.items || inv.itms || [];
      if (items.length) {
        for (const it of items) {
          const d = it.itm_det || it.det || it;
          txv += Number(d.txval) || 0; ig += Number(d.iamt) || 0;
          cg += Number(d.camt) || 0;  sg += Number(d.samt) || 0; cs += Number(d.csamt) || 0;
        }
      } else {
        txv = Number(inv.txval) || 0; ig = Number(inv.iamt) || 0;
        cg = Number(inv.camt) || 0;  sg = Number(inv.samt) || 0;
      }
      r.invoices += 1; r.total += Number(inv.val) || 0;
      r.taxable += txv; r.igst += ig; r.cgst += cg; r.sgst += sg; r.cess += cs;
      invoices.push({
        gstin, supplierName,
        inum: String(inv.inum || inv.invoice_number || '').trim(),
        date: inv.dt || inv.date || '',
        taxable: round2(txv), igst: round2(ig), cgst: round2(cg), sgst: round2(sg),
        itc: round2(ig + cg + sg), total: round2(Number(inv.val) || (txv + ig + cg + sg)),
      });
    }
  }
  Object.values(byGstin).forEach((r) => {
    ['taxable', 'igst', 'cgst', 'sgst', 'cess', 'total'].forEach((k) => { r[k] = round2(r[k]); });
  });
  return { byGstin, invoices, count: Object.keys(byGstin).length };
};

// Normalise an invoice number for matching (case/space/leading-zero tolerant).
// A number of zeros only keeps one: it is a number, not a missing one.
const normInv = (s) => String(s ?? '').toUpperCase().replace(/\s+/g, '').replace(/^0+(?=.)/, '');
const asWritten = (x) => String(x.inum ?? '').trim();

/** Entries of one invoice as one: added up. undefined when there are none. */
const addUp = (list) => (list.length < 2 ? list[0] : {
  ...list[0],
  taxable: list.reduce((a, x) => a + (x.taxable || 0), 0),
  itc: list.reduce((a, x) => a + (x.itc || 0), 0),
  notRecorded: list.some((x) => x.notRecorded),
});

// books / twoB are arrays of { gstin, inum, supplierName, taxable, igst, cgst, sgst, itc }.
// A books invoice marked `notRecorded` (no tax saved on the bill) cannot be
// compared: it gets its own status and is kept out of the ITC-at-risk figure.
export const reconcile2BInvoices = (books = [], twoB = []) => {
  // Which entries may be one invoice: same supplier, same number but for capitals,
  // spaces and leading zeros. Without a number: on its own.
  const groups = new Map();
  const put = (side) => (x, n) => {
    const key = `${String(x.gstin).toUpperCase()}|${normInv(x.inum) || `__NO_NUMBER_${side}_${n}`}`;
    if (!groups.has(key)) groups.set(key, { books: [], twoB: [] });
    groups.get(key)[side].push(x);
  };
  books.forEach(put('books')); twoB.forEach(put('twoB'));

  // One of these invoices in the file: every line of the books is of that one, however
  // it was typed. Several ("7" and "07"): those written exactly alike belong together
  // first, and only what is left is taken together.
  const pairs = [];
  for (const g of groups.values()) {
    const nos = new Set(g.twoB.map(asWritten));
    if (nos.size > 1) {
      for (const no of nos) {
        const alike = g.books.filter((x) => asWritten(x) === no);
        if (!alike.length) continue;
        pairs.push([addUp(alike), addUp(g.twoB.filter((x) => asWritten(x) === no))]);
        g.books = g.books.filter((x) => asWritten(x) !== no);
        g.twoB = g.twoB.filter((x) => asWritten(x) !== no);
      }
    }
    if (g.books.length || g.twoB.length) pairs.push([addUp(g.books), addUp(g.twoB)]);
  }

  const rows = [];
  for (const [b, t] of pairs) {
    const bItc = b?.itc || 0, tItc = t?.itc || 0;
    const bTax = b?.taxable || 0, tTax = t?.taxable || 0;
    let status;
    if (b?.notRecorded) status = 'RATE NOT RECORDED';
    else if (b && !t) status = 'MISSING IN 2B';
    else if (!b && t) status = 'MISSING IN BOOKS';
    else status = (Math.abs(bTax - tTax) < 1 && Math.abs(bItc - tItc) < 1) ? 'MATCHED' : 'MISMATCH';
    rows.push({
      gstin: (b || t).gstin, supplier: b?.supplierName || t?.supplierName || '—',
      inum: b?.inum || t?.inum || '—',
      booksTaxable: round2(bTax), b2bTaxable: round2(tTax),
      booksItc: round2(bItc), b2bItc: round2(tItc), diff: round2(bItc - tItc), status,
    });
  }
  const order = { 'MISMATCH': 0, 'MISSING IN 2B': 1, 'RATE NOT RECORDED': 2, 'MISSING IN BOOKS': 3, 'MATCHED': 4 };
  rows.sort((a, b) => (order[a.status] - order[b.status]) || a.gstin.localeCompare(b.gstin));
  const summary = {
    matched: rows.filter(r => r.status === 'MATCHED').length,
    mismatch: rows.filter(r => r.status === 'MISMATCH').length,
    missingIn2B: rows.filter(r => r.status === 'MISSING IN 2B').length,
    missingInBooks: rows.filter(r => r.status === 'MISSING IN BOOKS').length,
    notRecorded: rows.filter(r => r.status === 'RATE NOT RECORDED').length,
    booksItc: round2(rows.reduce((a, r) => a + r.booksItc, 0)),
    b2bItc: round2(rows.reduce((a, r) => a + r.b2bItc, 0)),
    atRiskItc: round2(rows.filter(r => r.status === 'MISSING IN 2B' || r.status === 'MISMATCH').reduce((a, r) => a + Math.max(0, r.booksItc - r.b2bItc), 0)),
  };
  return { rows, summary };
};

/**
 * The purchase register as 2B-comparable invoices, keyed by supplier GSTIN +
 * bill number. Tax is what each bill saved (purchaseTax); a bill with none is
 * marked notRecorded rather than backed out at 18%. Unregistered suppliers
 * carry no ITC and are skipped. `homeState` is the shop GSTIN's first two digits.
 */
export const buildBooksInvoices = (purchases = [], suppliers = [], homeState = '') => {
  const map = {};
  let noBill = 0, notRecorded = 0;
  (purchases || []).forEach((p) => {
    const sup = (suppliers || []).find(s => s.id === p.supplier_id) || {};
    // The GSTIN saved on the bill first: it is what the supplier filed under.
    const gstin = String(p.supplier_gstin || sup.gstin || '').trim().toUpperCase();
    if (!gstin) return; // unregistered supplier → no ITC, skip
    if (p.itc_eligible === false) return; // saved as no credit → nothing to match
    const bill = String(p.bill_no || '').trim();
    if (!bill) noBill += 1;
    const key = `${gstin}|${bill || `__NOBILL_${p.id}`}`;   // no bill no → unique → never matches
    const t = purchaseTax(p, { interstate: gstin.slice(0, 2) !== String(homeState || '') });
    if (!t.recorded) notRecorded += 1;
    if (!map[key]) map[key] = { gstin, inum: bill, supplierName: sup.name || p.supplier_name || '', date: p.date || '', taxable: 0, igst: 0, cgst: 0, sgst: 0, itc: 0, hasBill: !!bill, notRecorded: false };
    const r = map[key];
    if (!t.recorded) r.notRecorded = true;
    r.taxable += t.taxable; r.itc += t.tax;
    r.igst += t.igst; r.cgst += t.cgst; r.sgst += t.sgst;
  });
  const arr = Object.values(map);
  arr.forEach(r => ['taxable', 'igst', 'cgst', 'sgst', 'itc'].forEach(k => { r[k] = round2(r[k]); }));
  return { arr, noBill, notRecorded };
};

// books / twoB are maps keyed by GSTIN → { gstin, supplierName, taxable, igst, cgst, sgst }
export const reconcile2B = (books = {}, twoB = {}) => {
  const gstins = new Set([...Object.keys(books), ...Object.keys(twoB)]);
  const rows = [];
  for (const g of gstins) {
    const b = books[g];
    const t = twoB[g];
    const bTax = b?.taxable || 0, tTax = t?.taxable || 0;
    const bItc = (b?.igst || 0) + (b?.cgst || 0) + (b?.sgst || 0);
    const tItc = (t?.igst || 0) + (t?.cgst || 0) + (t?.sgst || 0);
    let status;
    if (b && !t) status = 'MISSING IN 2B';        // booked but supplier hasn't filed → ITC at risk
    else if (!b && t) status = 'MISSING IN BOOKS'; // in 2B but not recorded → unclaimed ITC
    else status = (Math.abs(bTax - tTax) < 1 && Math.abs(bItc - tItc) < 1) ? 'MATCHED' : 'MISMATCH';
    rows.push({
      gstin: g, supplier: b?.supplierName || t?.supplierName || '—',
      booksTaxable: round2(bTax), b2bTaxable: round2(tTax),
      booksItc: round2(bItc), b2bItc: round2(tItc),
      diff: round2(bItc - tItc), status,
    });
  }
  const order = { 'MISMATCH': 0, 'MISSING IN 2B': 1, 'MISSING IN BOOKS': 2, 'MATCHED': 3 };
  rows.sort((a, b) => (order[a.status] - order[b.status]) || (b.b2bItc - a.b2bItc));
  const summary = {
    matched: rows.filter(r => r.status === 'MATCHED').length,
    mismatch: rows.filter(r => r.status === 'MISMATCH').length,
    missingIn2B: rows.filter(r => r.status === 'MISSING IN 2B').length,
    missingInBooks: rows.filter(r => r.status === 'MISSING IN BOOKS').length,
    booksItc: round2(rows.reduce((a, r) => a + r.booksItc, 0)),
    b2bItc: round2(rows.reduce((a, r) => a + r.b2bItc, 0)),
    atRiskItc: round2(rows.filter(r => r.status === 'MISSING IN 2B' || r.status === 'MISMATCH').reduce((a, r) => a + Math.max(0, r.booksItc - r.b2bItc), 0)),
  };
  return { rows, summary };
};

// ─────────────────────────────────────────────────────────────────────────────
// Filing-pack exports — GST offline-tool Excel workbook, GSTR-3B portal JSON,
// and a "share with CA" WhatsApp summary. Added for the GST filing pack.
// ─────────────────────────────────────────────────────────────────────────────

const dl = (blob, filename) => {
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url; a.download = filename;
  document.body.appendChild(a); a.click(); document.body.removeChild(a);
  setTimeout(() => URL.revokeObjectURL(url), 3000);
};

/**
 * GSTR-1 Excel workbook matching the GST offline-tool template sheets:
 * b2b, b2cl, b2cs, hsn, docs. Headers follow the government template wording
 * so the offline tool's "Import Excel" maps columns without manual fixes.
 */
// The offline tool takes one row per invoice per rate. A rate that was not
// saved is left blank, so the CA sees it rather than a guessed 18.
const byRateRows = (r) => (r.rates && r.rates.length ? r.rates : [{ taxRate: r.taxRate, taxable: r.taxable, igst: r.igst, cgst: r.cgst, sgst: r.sgst, cess: r.cess }]);

export const downloadGSTR1Excel = async (gstr1, { gstin = '', fp = '' } = {}) => {
  const XLSX = await import('xlsx');
  const wb = XLSX.utils.book_new();

  const sheet = (name, headers, rows) => {
    const ws = XLSX.utils.aoa_to_sheet([headers, ...rows]);
    ws['!cols'] = headers.map(h => ({ wch: Math.max(14, String(h).length + 2) }));
    XLSX.utils.book_append_sheet(wb, ws, name);
  };

  sheet('b2b', [
    'GSTIN/UIN of Recipient', 'Invoice Number', 'Invoice date', 'Invoice Value',
    'Place Of Supply', 'Reverse Charge', 'Invoice Type', 'Rate',
    'Taxable Value', 'Integrated Tax', 'Central Tax', 'State/UT Tax',
  ], (gstr1.b2b || []).flatMap(r => byRateRows(r).map(x => [
    r.gstin, r.invoiceNo, r.date, round2(r.invoiceValue), r.placeOfSupply,
    r.reverseCharge || 'N', r.invoiceType || 'Regular', x.taxRate ?? '',
    round2(x.taxable), round2(x.igst), round2(x.cgst), round2(x.sgst),
  ])));

  sheet('b2cl', [
    'Invoice Number', 'Invoice date', 'Invoice Value', 'Place Of Supply',
    'Rate', 'Taxable Value', 'Integrated Tax', 'Cess Amount',
  ], (gstr1.b2cl || []).flatMap(r => byRateRows(r).map(x => [
    r.invoiceNo, r.date, round2(r.invoiceValue), r.placeOfSupply,
    x.taxRate ?? '', round2(x.taxable), round2(x.igst), round2(x.cess || 0),
  ])));

  sheet('b2cs', [
    'Type', 'Place Of Supply', 'Rate', 'Taxable Value',
    'Integrated Tax', 'Central Tax', 'State/UT Tax', 'Cess Amount',
  ], (gstr1.b2cs || []).map(r => [
    r.type || (r.igst > 0 ? 'OE' : 'OE'), r.placeOfSupply, r.taxRate ?? '',
    round2(r.taxable), round2(r.igst || 0), round2(r.cgst || 0),
    round2(r.sgst || 0), 0,
  ]));

  sheet('hsn', [
    'HSN', 'Description', 'UQC', 'Total Quantity', 'Total Value',
    'Taxable Value', 'Integrated Tax Amount', 'Central Tax Amount',
    'State/UT Tax Amount', 'Cess Amount', 'Rate',
  ], (gstr1.hsn || []).map(r => [
    r.hsn, r.description || '', r.uqc || 'NOS', round2(r.qty),
    round2((r.taxable || 0) + (r.cgst || 0) + (r.sgst || 0) + (r.igst || 0)),
    round2(r.taxable), round2(r.igst || 0), round2(r.cgst || 0),
    round2(r.sgst || 0), 0, r.taxRate ?? '',
  ]));

  sheet('docs', [
    'Nature of Document', 'Sr. No. From', 'Sr. No. To', 'Total Number', 'Cancelled',
  ], (gstr1.docs || []).map(r => [
    r.nature || 'Invoices for outward supply', r.from || '', r.to || '',
    r.total ?? r.count ?? 0, r.cancelled || 0,
  ]));

  const buf = XLSX.write(wb, { bookType: 'xlsx', type: 'array' });
  dl(new Blob([buf], { type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' }),
     `GSTR1_${gstin || 'export'}_${fp}.xlsx`);
};

/** GSTR-3B portal JSON (sup_details 3.1 + itc_elg 4A summary). */
export const downloadGSTR3BJSON = (g3b, { gstin = '', fp = '' } = {}) => {
  const a = (g3b?.section3_1 || [])[0] || {};
  const t = { taxable: a.taxable, igst: a.integratedTax, cgst: a.centralTax, sgst: a.stateTax, exempt: 0 };
  const net = (g3b?.section4 || [])[2] || {};
  const itc = { integratedTax: net.integratedTax, centralTax: net.centralTax, stateTax: net.stateTax, cess: net.cess };
  const json = {
    gstin,
    ret_period: fp,
    sup_details: {
      osup_det: { // 3.1(a) outward taxable supplies
        txval: round2(t.taxable || 0),
        iamt:  round2(t.igst || 0),
        camt:  round2(t.cgst || 0),
        samt:  round2(t.sgst || 0),
        csamt: 0,
      },
      osup_zero:  { txval: 0, iamt: 0, csamt: 0 },
      osup_nil_exmp: { txval: round2(t.exempt || 0) },
      isup_rev:   { txval: 0, iamt: 0, camt: 0, samt: 0, csamt: 0 },
      osup_nongst: { txval: 0 },
    },
    itc_elg: {
      itc_avl: [
        { ty: 'OTH',
          iamt: round2(itc.integratedTax || 0),
          camt: round2(itc.centralTax || 0),
          samt: round2(itc.stateTax || 0),
          csamt: round2(itc.cess || 0) },
      ],
      itc_rev: [], itc_net: {
        iamt: round2(itc.integratedTax || 0),
        camt: round2(itc.centralTax || 0),
        samt: round2(itc.stateTax || 0),
        csamt: round2(itc.cess || 0),
      }, itc_inelg: [],
    },
  };
  dl(new Blob([JSON.stringify(json, null, 2)], { type: 'application/json' }),
     `GSTR3B_${gstin || 'export'}_${fp}.json`);
};

/** GSTR-3B Excel summary (one-sheet, CA-friendly). */
export const downloadGSTR3BExcel = async (g3b, { gstin = '', fp = '' } = {}) => {
  const XLSX = await import('xlsx');
  const a = (g3b?.section3_1 || [])[0] || {};
  const t = { taxable: a.taxable, igst: a.integratedTax, cgst: a.centralTax, sgst: a.stateTax, exempt: 0 };
  const net = (g3b?.section4 || [])[2] || {};
  const itc = { integratedTax: net.integratedTax, centralTax: net.centralTax, stateTax: net.stateTax, cess: net.cess };
  const aoa = [
    ['GSTR-3B Summary', '', ''],
    ['GSTIN', gstin, ''],
    ['Period', fp, ''],
    [],
    ['Section', 'Description', 'Taxable Value', 'IGST', 'CGST', 'SGST'],
    ['3.1(a)', 'Outward taxable supplies', round2(t.taxable || 0), round2(t.igst || 0), round2(t.cgst || 0), round2(t.sgst || 0)],
    ['3.1(c)', 'Nil-rated / exempted', round2(t.exempt || 0), 0, 0, 0],
    [],
    ['4(A)', 'Eligible ITC (all other)', '', round2(itc.integratedTax || 0), round2(itc.centralTax || 0), round2(itc.stateTax || 0)],
    [],
    ['Net tax payable (outward − ITC)', '',
      '', round2((t.igst || 0) - (itc.integratedTax || 0)),
      round2((t.cgst || 0) - (itc.centralTax || 0)),
      round2((t.sgst || 0) - (itc.stateTax || 0))],
  ];
  const ws = XLSX.utils.aoa_to_sheet(aoa);
  ws['!cols'] = [{ wch: 12 }, { wch: 34 }, { wch: 16 }, { wch: 12 }, { wch: 12 }, { wch: 12 }];
  const wb = XLSX.utils.book_new();
  XLSX.utils.book_append_sheet(wb, ws, 'GSTR-3B');
  const buf = XLSX.write(wb, { bookType: 'xlsx', type: 'array' });
  dl(new Blob([buf], { type: 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' }),
     `GSTR3B_${gstin || 'export'}_${fp}.xlsx`);
};

/** Open WhatsApp with a filing summary for the CA (files go as a follow-up attach). */
export const shareGSTWithCA = ({ kind = 'GSTR-1', gstin = '', fp = '', totals = {} }) => {
  const msg = encodeURIComponent(
    `${kind} ready for filing\n` +
    `GSTIN: ${gstin}\nPeriod: ${fp}\n` +
    `Taxable: ₹${round2(totals.taxable || 0).toLocaleString('en-IN')}\n` +
    `CGST: ₹${round2(totals.cgst || 0).toLocaleString('en-IN')} · ` +
    `SGST: ₹${round2(totals.sgst || 0).toLocaleString('en-IN')} · ` +
    `IGST: ₹${round2(totals.igst || 0).toLocaleString('en-IN')}\n\n` +
    `Files exported from bookledger — attaching the Excel/JSON next.`
  );
  window.open(`https://wa.me/?text=${msg}`, '_blank');
};
