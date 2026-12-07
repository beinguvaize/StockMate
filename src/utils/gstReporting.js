/**
 * gstReporting.js
 * ---------------
 * Utilities for building GSTR-1 and GSTR-3B returns from operational data.
 * India-specific: CGST + SGST (intra-state) vs IGST (inter-state).
 */

import { round2, formatINR } from './financialCalculations';
import { computeLineTax } from '../lib/taxLine';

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

const NR = 'NR'; // byRate / byHSN key for "rate not recorded"
const taxModeOf = (m) => String(m || 'EXCLUSIVE').toUpperCase();

// ---- Build tax lines from a sale ----
// A sale = one invoice. Each line's saved taxRate (snapshotted at billing) and
// cess are used; the shop's tax mode decides whether the price already holds
// the tax (INCLUSIVE), has it added (EXCLUSIVE), or carries none (NONE), the
// same rule as the server's sale_gst_amount.
//
// Lines with no saved rate, and sales with no lines at all, are NOT taxed at
// a guessed rate. Their value goes to `notRecorded` and stays out of the tax
// totals.
//
// NOTE: The `sales` table stores client info in a JSONB `customerInfo` field,
// not as a foreign key column.
export const buildTaxLinesFromSale = (sale, { businessState = '', clients = [], taxMode = 'EXCLUSIVE' } = {}) => {
  // Client lookup — customerInfo is a JSONB blob: { id, name, gstin, state, ... }
  const customerId =
    sale.customerInfo?.id ||
    sale.customerInfo?.clientId ||
    sale.clientId ||
    sale.client_id ||
    null;
  const client = customerId ? clients.find((c) => c.id === customerId) : null;

  const clientGSTIN =
    client?.gstin || client?.gst_no ||
    sale.customerInfo?.gstin || sale.customerInfo?.gst_no ||
    sale.gstin || '';
  const clientState =
    client?.state ||
    sale.customerInfo?.state ||
    sale.client_state || '';

  const isB2B = hasValidGSTIN(clientGSTIN);
  const interstate = isInterstate(businessState, clientState);
  const mode = taxModeOf(taxMode);

  // Sale-level amounts (may be null for older records)
  const directSubtotal = Number(sale.subtotal) || 0;
  const directTax     = Number(sale.tax) || 0;
  const directTotal   = Number(sale.totalAmount) || 0;

  const hasItems = Array.isArray(sale.items) && sale.items.length > 0;

  let taxable = 0, cgst = 0, sgst = 0, igst = 0, cess = 0;
  const byRate = {}; // taxRate -> { taxable, cgst, sgst, igst, cess }
  const byHSN = {};  // key -> { hsn, taxRate, uqc, qty, taxable, cgst, sgst, igst, cess }
  // Value of lines with no saved rate (price as billed, tax not separable).
  const notRecorded = { value: 0, lines: 0, savedTax: 0 };

  if (hasItems) {
    sale.items.forEach((item) => {
      const qty      = Number(item.qty ?? item.quantity) || 1;
      const rate     = Number(item.rate ?? item.sellingPrice ?? item.price) || 0;
      const discount = Number(item.discount ?? 0);
      const saved    = recordedRate(item.taxRate, item.tax_rate, sale.taxRate);
      // Compensation cess (ad-valorem %) — 0 unless the product is a cess good.
      const cessRate = mode === 'NONE' ? 0 : Number(item.cess ?? item.cess_rate ?? 0);
      const hsn      = String(item.hsn_code || item.hsn || '---');
      const uqc      = String(item.uqc || item.unit || 'NOS').toUpperCase();

      if (saved === null && mode !== 'NONE') {
        notRecorded.value += qty * rate - discount;
        notRecorded.lines += 1;
        return;
      }
      const taxRate = mode === 'NONE' ? 0 : saved;

      // Shared per-line math (same primitive the billing engine uses).
      const L = computeLineTax({ qty, rate, discountAbs: discount, taxRate, cessRate, interstate, inclusive: mode === 'INCLUSIVE' });
      const itemTaxable = L.taxable;
      const itemCess    = L.cess;
      const itemCgst = L.cgst, itemSgst = L.sgst, itemIgst = L.igst;

      taxable += itemTaxable;
      cgst    += itemCgst;
      sgst    += itemSgst;
      igst    += itemIgst;
      cess    += itemCess;

      // By rate
      if (!byRate[taxRate]) byRate[taxRate] = { taxRate, taxable: 0, cgst: 0, sgst: 0, igst: 0, cess: 0 };
      byRate[taxRate].taxable += itemTaxable;
      byRate[taxRate].cgst    += itemCgst;
      byRate[taxRate].sgst    += itemSgst;
      byRate[taxRate].igst    += itemIgst;
      byRate[taxRate].cess    += itemCess;

      // By HSN
      const hsnKey = `${hsn}|${taxRate}|${uqc}`;
      if (!byHSN[hsnKey]) {
        // Use the first product's name as a human-readable HSN description
        // (no HSN master in the app; the GST portal auto-fills the official one).
        byHSN[hsnKey] = { hsn, description: String(item.name || item.productName || '').trim(), taxRate, uqc, qty: 0, taxable: 0, cgst: 0, sgst: 0, igst: 0, cess: 0 };
      }
      byHSN[hsnKey].qty     += qty;
      byHSN[hsnKey].taxable += itemTaxable;
      byHSN[hsnKey].cgst    += itemCgst;
      byHSN[hsnKey].sgst    += itemSgst;
      byHSN[hsnKey].igst    += itemIgst;
      byHSN[hsnKey].cess    += itemCess;
    });
    // The bill's saved tax is shown beside unrecorded lines only when the
    // whole bill is unrecorded; on a mixed bill it cannot be apportioned.
    if (notRecorded.lines > 0 && taxable === 0) notRecorded.savedTax = directTax;
  } else if (mode === 'NONE') {
    taxable = directSubtotal || directTotal;
    byRate[0] = { taxRate: 0, taxable, cgst: 0, sgst: 0, igst: 0, cess: 0 };
  } else {
    // No lines: no rate was saved. Value is shown, never taxed at a guess.
    notRecorded.value = directSubtotal || directTotal;
    notRecorded.lines = 1;
    notRecorded.savedTax = directTax;
  }

  const invoiceValue = taxable + cgst + sgst + igst + cess + notRecorded.value;

  return {
    saleId: sale.id,
    // sales table uses `id` as invoice identifier — no separate invoice_number column
    invoiceNo: sale.invoice_number || sale.invoiceNo || sale.id || '',
    date: sale.date,
    clientName: client?.name || sale.customerInfo?.name || sale.client_name || 'Walk-in',
    clientGSTIN,
    clientState,
    stateCode: getStateCode(clientState),
    isB2B,
    isInterstate: interstate,
    taxable: round2(taxable),
    cgst: round2(cgst),
    sgst: round2(sgst),
    igst: round2(igst),
    cess: round2(cess),
    invoiceValue: round2(invoiceValue),
    notRecorded: notRecorded.lines > 0
      ? { value: round2(notRecorded.value), lines: notRecorded.lines, savedTax: round2(notRecorded.savedTax) }
      : null,
    // A wholly unrated bill that still saved its tax amount: the taxable value
    // that amount sits on, for GSTR-3B 3.1(a) (owner approved). The bill total
    // less its saved tax when a total was saved; otherwise the line value, less
    // the tax when prices include it.
    savedTaxTaxable: notRecorded.lines > 0 && taxable === 0 && notRecorded.savedTax > 0
      ? round2(directTotal > 0
        ? directTotal - notRecorded.savedTax
        : (mode === 'INCLUSIVE' ? notRecorded.value - notRecorded.savedTax : notRecorded.value))
      : null,
    byRate: Object.values(byRate).map((r) => ({
      ...r,
      taxable: round2(r.taxable),
      cgst: round2(r.cgst),
      sgst: round2(r.sgst),
      igst: round2(r.igst),
      cess: round2(r.cess || 0),
    })),
    byHSN: Object.values(byHSN).map((h) => ({
      ...h,
      taxable: round2(h.taxable),
      cgst: round2(h.cgst),
      sgst: round2(h.sgst),
      igst: round2(h.igst),
      cess: round2(h.cess || 0),
    })),
  };
};

// ---- Build tax lines from a formal Invoice row ----
// Invoices created via InvoiceBuilder store CGST/SGST/IGST directly.
// This is more accurate than deriving from sales items.
export const buildTaxLinesFromInvoice = (inv, { businessState = '', clients = [] } = {}) => {
  const client = clients.find((c) => c.id === inv.client_id) || null;
  const clientGSTIN = client?.gstin || client?.gst_no || '';
  const clientState  = client?.state || '';
  const isB2B        = hasValidGSTIN(clientGSTIN);
  const interstate   = inv.is_interstate ?? isInterstate(businessState, clientState);

  const taxable      = round2(Number(inv.taxable_amount) || 0);
  const cgst         = round2(Number(inv.cgst_amount) || 0);
  const sgst         = round2(Number(inv.sgst_amount) || 0);
  const igst         = round2(Number(inv.igst_amount) || 0);
  const invoiceValue = round2(Number(inv.grand_total) || (taxable + cgst + sgst + igst));

  // HSN / rate from items. The invoice's CGST/SGST/IGST are SAVED amounts and
  // are always what is filed; the items only spread them across rates. When
  // any item has no saved rate the spread is unknown, so the whole invoice
  // sits under "rate not recorded" in the rate-wise tables (never 18%).
  const byRate = {};
  const byHSN  = {};
  const rawItems = Array.isArray(inv.items) && inv.items.length ? inv.items : [];
  const allRated = rawItems.length > 0 && rawItems.every((it) => recordedRate(it.taxRate, it.tax_rate) !== null);

  if (allRated) {
    rawItems.forEach((item) => {
      const qty       = Number(item.qty ?? item.quantity) || 1;
      const rate      = Number(item.rate ?? item.sellingPrice ?? item.price) || 0;
      const discount  = Number(item.discount ?? 0);
      const taxRate   = recordedRate(item.taxRate, item.tax_rate);
      const hsn       = String(item.hsn_code || item.hsn || '---');
      const uqc       = String(item.uqc || item.unit || 'NOS').toUpperCase();
      const itemTax   = round2((rate * qty - discount) * taxRate / 100);
      const itemTaxable = round2(rate * qty - discount);
      const itemCgst  = interstate ? 0 : round2(itemTax / 2);
      const itemSgst  = interstate ? 0 : round2(itemTax / 2);
      const itemIgst  = interstate ? itemTax : 0;

      if (!byRate[taxRate]) byRate[taxRate] = { taxRate, taxable: 0, cgst: 0, sgst: 0, igst: 0 };
      byRate[taxRate].taxable += itemTaxable;
      byRate[taxRate].cgst    += itemCgst;
      byRate[taxRate].sgst    += itemSgst;
      byRate[taxRate].igst    += itemIgst;

      const hsnKey = `${hsn}|${taxRate}|${uqc}`;
      if (!byHSN[hsnKey]) byHSN[hsnKey] = { hsn, taxRate, uqc, qty: 0, taxable: 0, cgst: 0, sgst: 0, igst: 0 };
      byHSN[hsnKey].qty     += qty;
      byHSN[hsnKey].taxable += itemTaxable;
      byHSN[hsnKey].cgst    += itemCgst;
      byHSN[hsnKey].sgst    += itemSgst;
      byHSN[hsnKey].igst    += itemIgst;
    });
  } else {
    const qty = rawItems.reduce((a, it) => a + (Number(it.qty ?? it.quantity) || 1), 0) || 1;
    byRate[NR] = { taxRate: null, taxable, cgst, sgst, igst };
    byHSN[`---|${NR}|NOS`] = { hsn: '---', taxRate: null, uqc: 'NOS', qty, taxable, cgst, sgst, igst };
  }

  return {
    saleId: inv.sale_id || inv.id,
    invoiceNo: inv.invoice_number || inv.id,
    date: inv.invoice_date || (inv.date ? String(inv.date).split('T')[0] : ''),
    clientName: client?.name || inv.client_name || 'Walk-in',
    clientGSTIN,
    clientState,
    stateCode: getStateCode(clientState),
    isB2B,
    isInterstate: interstate,
    taxable,
    cgst,
    sgst,
    igst,
    invoiceValue,
    notRecorded: null,
    rateNotRecorded: !allRated,
    byRate: Object.values(byRate).map((r) => ({ ...r, taxable: round2(r.taxable), cgst: round2(r.cgst), sgst: round2(r.sgst), igst: round2(r.igst) })),
    byHSN:  Object.values(byHSN).map((h) => ({ ...h, taxable: round2(h.taxable), cgst: round2(h.cgst), sgst: round2(h.sgst), igst: round2(h.igst) })),
  };
};

// ---- GSTR-1 section builders ----

/**
 * Returns object with sections:
 *   b2b:   B2B invoices (to registered buyers)
 *   b2cl:  Inter-state B2C invoices > ₹2.5L
 *   b2cs:  Intra-state B2C + small inter-state (grouped by state & rate)
 *   hsn:   HSN-wise summary
 *   docs:  Document-issued summary
 *   totals: Grand totals
 */
export const buildGSTR1 = (sales = [], { businessState = '', clients = [], invoices = [], taxMode = 'EXCLUSIVE' } = {}) => {
  // Prefer invoice rows (have accurate stored CGST/SGST/IGST) over re-deriving from sales.
  // Build a Set of sale_ids covered by invoices to avoid double-counting.
  const invoiceSaleIds = new Set(invoices.map((inv) => inv.sale_id).filter(Boolean));

  const invoiceLines = invoices.map((inv) =>
    buildTaxLinesFromInvoice(inv, { businessState, clients })
  );

  // Only process sales that don't have a corresponding invoice
  const saleLinesOnly = sales
    .filter((s) => !invoiceSaleIds.has(s.id))
    .map((s) => buildTaxLinesFromSale(s, { businessState, clients, taxMode }));

  const lines = [...invoiceLines, ...saleLinesOnly];

  const b2b = [];
  const b2cl = [];
  const b2csMap = {}; // key: state|rate
  const hsnMap = {};  // key: hsn|rate|uqc
  let invoiceCount = 0;

  // One invoice's single rate, or null when it has several or none recorded.
  // Never defaulted to 18%: a null shows as "Mixed" / "Not recorded".
  const oneRate = (l) => (l.byRate.length === 1 ? l.byRate[0].taxRate : null);

  lines.forEach((l) => {
    invoiceCount++;

    if (l.isB2B) {
      b2b.push({
        gstin: l.clientGSTIN,
        invoiceNo: l.invoiceNo,
        date: l.date,
        invoiceValue: l.invoiceValue,
        placeOfSupply: `${l.stateCode} - ${l.clientState}`,
        reverseCharge: 'N',
        invoiceType: 'Regular',
        taxRate: oneRate(l),
        rates: l.byRate,
        taxable: l.taxable,
        cgst: l.cgst,
        sgst: l.sgst,
        igst: l.igst,
      });
    } else if (l.isInterstate && l.invoiceValue > B2CL_THRESHOLD) {
      b2cl.push({
        invoiceNo: l.invoiceNo,
        date: l.date,
        invoiceValue: l.invoiceValue,
        placeOfSupply: `${l.stateCode} - ${l.clientState}`,
        taxRate: oneRate(l),
        rates: l.byRate,
        taxable: l.taxable,
        igst: l.igst,
        cess: 0,
      });
    } else {
      // B2CS — group by state + rate
      l.byRate.forEach((r) => {
        const key = `${l.stateCode || 'INTRA'}|${r.taxRate ?? NR}`;
        if (!b2csMap[key]) {
          b2csMap[key] = {
            type: l.isInterstate ? 'Inter-State' : 'Intra-State',
            stateCode: l.stateCode,
            state: l.clientState || 'Within State',
            taxRate: r.taxRate,
            taxable: 0, cgst: 0, sgst: 0, igst: 0,
            invoices: 0,
          };
        }
        b2csMap[key].taxable += r.taxable;
        b2csMap[key].cgst += r.cgst;
        b2csMap[key].sgst += r.sgst;
        b2csMap[key].igst += r.igst;
        b2csMap[key].invoices += 1;
      });
    }

    // HSN summary
    l.byHSN.forEach((h) => {
      const key = `${h.hsn}|${h.taxRate}|${h.uqc}`;
      if (!hsnMap[key]) {
        hsnMap[key] = {
          hsn: h.hsn, description: h.description || '', uqc: h.uqc, taxRate: h.taxRate,
          qty: 0, taxable: 0, cgst: 0, sgst: 0, igst: 0, totalValue: 0,
        };
      }
      hsnMap[key].qty += h.qty;
      hsnMap[key].taxable += h.taxable;
      hsnMap[key].cgst += h.cgst;
      hsnMap[key].sgst += h.sgst;
      hsnMap[key].igst += h.igst;
      hsnMap[key].totalValue += h.taxable + h.cgst + h.sgst + h.igst;
    });
  });

  const b2cs = Object.values(b2csMap).map((r) => ({
    ...r,
    taxable: round2(r.taxable),
    cgst: round2(r.cgst),
    sgst: round2(r.sgst),
    igst: round2(r.igst),
  }));

  const hsn = Object.values(hsnMap).map((h) => ({
    ...h,
    taxable: round2(h.taxable),
    cgst: round2(h.cgst),
    sgst: round2(h.sgst),
    igst: round2(h.igst),
    totalValue: round2(h.totalValue),
  }));

  const docs = [
    {
      natureOfDoc: 'Invoices for outward supply',
      from: b2b[0]?.invoiceNo || b2cl[0]?.invoiceNo || '—',
      to: lines[lines.length - 1]?.invoiceNo || '—',
      total: invoiceCount,
      cancelled: 0,
      net: invoiceCount,
    },
  ];

  // Grand totals
  const totals = {
    taxable: round2(lines.reduce((a, l) => a + l.taxable, 0)),
    cgst: round2(lines.reduce((a, l) => a + l.cgst, 0)),
    sgst: round2(lines.reduce((a, l) => a + l.sgst, 0)),
    igst: round2(lines.reduce((a, l) => a + l.igst, 0)),
    cess: round2(lines.reduce((a, l) => a + (l.cess || 0), 0)),
    invoiceValue: round2(lines.reduce((a, l) => a + l.invoiceValue, 0)),
    invoiceCount,
  };

  // Bills (or lines) with no saved rate: their value is outside every tax
  // total above, and is reported here with a count instead.
  const nrLines = lines.filter((l) => l.notRecorded);
  const notRecorded = {
    bills: nrLines.length,
    lines: nrLines.reduce((a, l) => a + l.notRecorded.lines, 0),
    value: round2(nrLines.reduce((a, l) => a + l.notRecorded.value, 0)),
    savedTax: round2(nrLines.reduce((a, l) => a + l.notRecorded.savedTax, 0)),
    // Invoices whose saved tax IS filed but cannot be split by rate.
    invoicesWithoutRate: lines.filter((l) => l.rateNotRecorded).length,
  };

  return { b2b, b2cl, b2cs, hsn, docs, totals, lines, notRecorded };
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
 * GSTR-3B is a summary return. The outward side is the server's
 * (outwardFromServer); ITC is the tax saved on purchases (purchaseTax).
 */
export const buildGSTR3B = (outward = null, purchases = [], _expenses = [], { businessState = '', suppliers = [] } = {}) => {
  const out = outwardFromServer(outward);
  const taxableSupplies = out.taxableSupplies;

  // 4. Eligible ITC — from purchases.
  // ITC can ONLY be claimed on a tax invoice from a GST-REGISTERED supplier
  // (Sec 16). Purchases from unregistered suppliers carry no claimable input
  // tax — counting them silently over-claimed ITC and understated GST payable.
  // Build the set of registered supplier ids; skip everyone else. The tax on
  // those skipped purchases is surfaced as ineligible ITC for transparency.
  // A bill with no saved tax claims nothing and is counted as not recorded.
  const registeredSupplierIds = new Set(
    (suppliers || [])
      .filter((s) => hasValidGSTIN(s.gstin || s.gst_no))
      .map((s) => s.id)
  );
  const itcByType = { centralTax: 0, stateTax: 0, integratedTax: 0, cess: 0 };
  const ineligibleByType = { centralTax: 0, stateTax: 0, integratedTax: 0 };
  let ineligibleITC = 0;
  const itcNotRecorded = { bills: 0, value: 0 };
  purchases.forEach((p) => {
    const supplierState = p.supplier_state || '';
    const isInter  = supplierState ? isInterstate(businessState, supplierState) : false;
    const t = purchaseTax(p, { interstate: isInter });
    if (!t.recorded) {
      itcNotRecorded.bills += 1;
      itcNotRecorded.value += t.gross;
      return;
    }
    const supplierRegistered =
      registeredSupplierIds.has(p.supplier_id) || hasValidGSTIN(p.supplier_gstin);
    // The server's saved verdict wins when there is one (a composition shop's
    // registered supplier is still no credit); old lines fall back to GSTIN.
    if (!supplierRegistered || t.itcEligible === false) {
      ineligibleITC += t.tax; // real cost, but not creditable
      ineligibleByType.integratedTax += t.igst;
      ineligibleByType.centralTax += t.cgst;
      ineligibleByType.stateTax += t.sgst;
      return;
    }
    itcByType.integratedTax += t.igst;
    itcByType.centralTax    += t.cgst;
    itcByType.stateTax      += t.sgst;
  });
  itcNotRecorded.value = round2(itcNotRecorded.value);

  // Round
  Object.keys(itcByType).forEach((k) => { itcByType[k] = round2(itcByType[k]); });
  ineligibleITC = round2(ineligibleITC);

  // 6.1 — Tax payable
  const taxPayable = {
    integratedTax: round2(Math.max(taxableSupplies.igst - itcByType.integratedTax, 0)),
    centralTax: round2(Math.max(taxableSupplies.cgst - itcByType.centralTax, 0)),
    stateTax: round2(Math.max(taxableSupplies.sgst - itcByType.stateTax, 0)),
    cess: round2(Math.max((taxableSupplies.cess || 0) - itcByType.cess, 0)),
  };

  // Total tax liability (gross, before ITC)
  const grossTax = round2(taxableSupplies.cgst + taxableSupplies.sgst + taxableSupplies.igst);
  const totalITC = round2(itcByType.centralTax + itcByType.stateTax + itcByType.integratedTax);
  const netTaxDue = round2(
    taxPayable.integratedTax + taxPayable.centralTax + taxPayable.stateTax + taxPayable.cess
  );

  return {
    section3_1: out.section3_1,
    section3_2: out.section3_2,
    // Section 4 — ITC
    section4: [
      { row: '(A) ITC Available (whether in full or part)', integratedTax: itcByType.integratedTax, centralTax: itcByType.centralTax, stateTax: itcByType.stateTax, cess: 0 },
      { row: '(B) ITC Reversed', integratedTax: 0, centralTax: 0, stateTax: 0, cess: 0 },
      { row: '(C) Net ITC Available', integratedTax: itcByType.integratedTax, centralTax: itcByType.centralTax, stateTax: itcByType.stateTax, cess: 0 },
      { row: '(D) Ineligible ITC (no GSTIN, or shop not on regular GST)', integratedTax: round2(ineligibleByType.integratedTax), centralTax: round2(ineligibleByType.centralTax), stateTax: round2(ineligibleByType.stateTax), cess: 0 },
      // Not a return row: purchases with no saved tax claim no ITC at all.
      ...(itcNotRecorded.bills > 0 ? [{
        row: `Rate not recorded: ${itcNotRecorded.bills} purchase${itcNotRecorded.bills === 1 ? '' : 's'}, no ITC taken`,
        integratedTax: 0, centralTax: 0, stateTax: 0, cess: 0,
        notRecorded: true, bills: itcNotRecorded.bills, value: itcNotRecorded.value,
      }] : []),
    ],
    // Section 5 — exempt/nil
    section5: [
      { row: 'From a supplier under composition scheme, Exempt, Nil rated', interstate: 0, intrastate: 0 },
      { row: 'Non-GST supply', interstate: 0, intrastate: 0 },
    ],
    // Section 6.1 — Tax payable
    section6_1: [
      { row: 'Integrated Tax', taxPayable: taxPayable.integratedTax, paidThroughITC: itcByType.integratedTax, paidInCash: Math.max(taxPayable.integratedTax, 0) },
      { row: 'Central Tax', taxPayable: taxPayable.centralTax, paidThroughITC: itcByType.centralTax, paidInCash: Math.max(taxPayable.centralTax, 0) },
      { row: 'State/UT Tax', taxPayable: taxPayable.stateTax, paidThroughITC: itcByType.stateTax, paidInCash: Math.max(taxPayable.stateTax, 0) },
      { row: 'Cess', taxPayable: 0, paidThroughITC: 0, paidInCash: 0 },
    ],
    summary: {
      grossTax,
      totalITC,
      ineligibleITC, // input tax on unregistered-supplier purchases — not claimable
      netTaxDue,
      totalTurnover: taxableSupplies.taxable,
      invoiceCount: out.invoiceCount,
    },
    // Counted, never taxed at a guess.
    notRecorded: { sales: out.notRecorded, purchases: itcNotRecorded },
    outwardNote: out.note,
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
const normInv = (s) => String(s || '').toUpperCase().replace(/\s+/g, '').replace(/^0+/, '');

// books / twoB are arrays of { gstin, inum, supplierName, taxable, igst, cgst, sgst, itc }.
// A books invoice marked `notRecorded` (no tax saved on the bill) cannot be
// compared: it gets its own status and is kept out of the ITC-at-risk figure.
export const reconcile2BInvoices = (books = [], twoB = []) => {
  const key = (g, i) => `${String(g).toUpperCase()}|${normInv(i)}`;
  const bMap = {}, tMap = {};
  books.forEach((b) => { bMap[key(b.gstin, b.inum)] = b; });
  twoB.forEach((t) => { tMap[key(t.gstin, t.inum)] = t; });

  const keys = new Set([...Object.keys(bMap), ...Object.keys(tMap)]);
  const rows = [];
  for (const k of keys) {
    const b = bMap[k], t = tMap[k];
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
// GST credit set-off worksheet — applies the statutory utilisation order of
// Sec 49 / 49A / 49B (post-2019): IGST credit clears IGST then CGST then SGST;
// CGST credit clears CGST then IGST; SGST/UTGST credit clears SGST then IGST;
// Cess only against Cess. Returns ITC used + cash payable + closing ITC by head.
// Inputs are plain {igst,cgst,sgst,cess} liability + available-ITC objects.
// ─────────────────────────────────────────────────────────────────────────────
export const computeGstSetOff = (output = {}, itc = {}) => {
  let li = Number(output.igst) || 0, lc = Number(output.cgst) || 0,
      ls = Number(output.sgst) || 0, lcs = Number(output.cess) || 0;
  let ci = Number(itc.igst) || 0, cc = Number(itc.cgst) || 0,
      cs = Number(itc.sgst) || 0, ccs = Number(itc.cess) || 0;

  const take = (avail, due) => Math.min(avail, due);
  const u = { igstToIgst: 0, igstToCgst: 0, igstToSgst: 0, cgstToCgst: 0, cgstToIgst: 0, sgstToSgst: 0, sgstToIgst: 0, cessToCess: 0 };

  // 1. IGST credit → IGST, CGST, SGST (in that order)
  u.igstToIgst = take(ci, li); li -= u.igstToIgst; ci -= u.igstToIgst;
  u.igstToCgst = take(ci, lc); lc -= u.igstToCgst; ci -= u.igstToCgst;
  u.igstToSgst = take(ci, ls); ls -= u.igstToSgst; ci -= u.igstToSgst;
  // 2. CGST credit → CGST, then IGST
  u.cgstToCgst = take(cc, lc); lc -= u.cgstToCgst; cc -= u.cgstToCgst;
  u.cgstToIgst = take(cc, li); li -= u.cgstToIgst; cc -= u.cgstToIgst;
  // 3. SGST/UTGST credit → SGST, then IGST
  u.sgstToSgst = take(cs, ls); ls -= u.sgstToSgst; cs -= u.sgstToSgst;
  u.sgstToIgst = take(cs, li); li -= u.sgstToIgst; cs -= u.sgstToIgst;
  // 4. Cess → Cess only
  u.cessToCess = take(ccs, lcs); lcs -= u.cessToCess; ccs -= u.cessToCess;

  return {
    detail: u,
    itcUsed: {
      igst: round2(u.igstToIgst + u.cgstToIgst + u.sgstToIgst),
      cgst: round2(u.cgstToCgst + u.igstToCgst),
      sgst: round2(u.sgstToSgst + u.igstToSgst),
      cess: round2(u.cessToCess),
    },
    cash: { igst: round2(li), cgst: round2(lc), sgst: round2(ls), cess: round2(lcs) },
    itcClosing: { igst: round2(ci), cgst: round2(cc), sgst: round2(cs), cess: round2(ccs) },
  };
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
