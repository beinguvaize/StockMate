import { describe, it, expect } from 'vitest';
import {
  gstr1FromServer, buildGSTR3B, buildGSTR1PortalJSON, inwardFromServer,
  purchaseTax, buildBooksInvoices, reconcile2BInvoices, recordedRate, rateLabel, setoffFromServer, buildItcLedger,
} from './gstReporting';

// A fixed sample, worked by hand. Names and GSTINs are made up.
const suppliers = [
  { id: 'sup1', name: 'Supplier One', gstin: '32AAAAA0000A1Z5' },
  { id: 'sup2', name: 'Supplier Two' }, // unregistered
];
const purchases = [
  { id: 'P1', supplier_id: 'sup1', total_amount: 1180, tax_rate: 18, bill_no: 'B1' }, // 180 backed out of a saved rate
  { id: 'P2', supplier_id: 'sup1', total_amount: 590, bill_no: 'B2' },               // nothing saved
  { id: 'P3', supplier_id: 'sup2', total_amount: 550, tax: 50 },                      // unregistered: ineligible
];

// get_gstr1_outward's answer for a made-up month (shape as the SQL returns
// it). Worked by hand.
const g1Server = {
  period_from: '2026-11-01', period_to: '2026-11-30', tax_mode: 'EXCLUSIVE',
  bills: [
    // registered buyer, same state, two rates: 2 x 100 @ 18% + 1 x 50 @ 5%
    { id: 'S1', invoice_no: 'B-1', date: '2026-11-03', party_name: 'Buyer One', gstin: '32ABCDE1234F1Z5',
      b2b: true, inter: false, place_of_supply: 'Kerala', source: 'LINES',
      value: 288.5, taxable: 250, tax: 38.5, igst: 0, cgst: 19.25, sgst: 19.25,
      rates: [{ rate: 5, taxable: 50, igst: 0, cgst: 1.25, sgst: 1.25 }, { rate: 18, taxable: 200, igst: 0, cgst: 18, sgst: 18 }] },
    // unregistered buyer in another state, small: B2CS inter-state
    { id: 'S2', invoice_no: 'B-2', date: '2026-11-10', party_name: 'Buyer Two', gstin: null,
      b2b: false, inter: true, place_of_supply: 'Tamil Nadu', source: 'STORED',
      value: 111.99, taxable: 99.99, tax: 12, igst: 12, cgst: 0, sgst: 0,
      rates: [{ rate: 12, taxable: 99.99, igst: 12, cgst: 0, sgst: 0 }] },
    // walk-in, a real 0% line
    { id: 'S3', invoice_no: 'B-3', date: '2026-11-12', party_name: null, gstin: null,
      b2b: false, inter: false, place_of_supply: null, source: 'LINES',
      value: 10, taxable: 10, tax: 0, igst: 0, cgst: 0, sgst: 0,
      rates: [{ rate: 0, taxable: 10, igst: 0, cgst: 0, sgst: 0 }] },
    // a large inter-state bill to an unregistered buyer: B2CL
    { id: 'S4', invoice_no: 'B-4', date: '2026-11-14', party_name: 'Buyer Three', gstin: null,
      b2b: false, inter: true, place_of_supply: 'Karnataka', source: 'INVOICE',
      value: 295000, taxable: 250000, tax: 45000, igst: 45000, cgst: 0, sgst: 0,
      rates: [{ rate: 18, taxable: 250000, igst: 45000, cgst: 0, sgst: 0 }] },
    // a formal invoice whose saved GST has no rate split
    { id: 'S5', invoice_no: 'INV/5', date: '2026-11-15', party_name: 'Buyer One', gstin: '32ABCDE1234F1Z5',
      b2b: true, inter: false, place_of_supply: 'Kerala', source: 'INVOICE',
      value: 1180, taxable: 1000, tax: 180, igst: 0, cgst: 90, sgst: 90,
      rates: [{ rate: null, taxable: 1000, igst: 0, cgst: 90, sgst: 90 }] },
  ],
  totals: { bills: 5, value: 296590.49, taxable: 251359.99, igst: 45012, cgst: 109.25, sgst: 109.25, tax: 45230.5 },
  returns: { count: 1, value: 118, taxable: 100, igst: 0, cgst: 9, sgst: 9, tax: 18 },
  hsn: [
    { hsn: '---', description: null, uqc: 'NOS', rate: null, qty: 1, taxable: 1000, igst: 0, cgst: 90, sgst: 90 },
    { hsn: '1001', description: 'Rice', uqc: 'KGS', rate: 18, qty: 2, taxable: 200, igst: 0, cgst: 18, sgst: 18 },
  ],
  gstr3b: { unknown: {
    rate_not_recorded: { bills: 1, returns: 0, value: 500 },
    no_lines_no_tax: { bills: 0, returns: 0, value: 0 },
    gst_above_bill: { bills: 1, returns: 0, value: 40 },
  } },
};

describe('GSTR-1 comes from the server, per bill', () => {
  const g1 = gstr1FromServer(g1Server);

  it('bills are sorted into B2B, B2CL and B2CS by the server\'s flags', () => {
    expect(g1.b2b.map((r) => r.invoiceNo)).toEqual(['B-1', 'INV/5']);
    expect(g1.b2cl.map((r) => r.invoiceNo)).toEqual(['B-4']);
    expect(g1.b2b[0]).toMatchObject({ gstin: '32ABCDE1234F1Z5', placeOfSupply: '32 - Kerala', invoiceValue: 288.5,
      taxable: 250, cgst: 19.25, sgst: 19.25, igst: 0, reverseCharge: 'N', invoiceType: 'Regular' });
    expect(g1.b2cl[0]).toMatchObject({ placeOfSupply: '29 - Karnataka', igst: 45000, taxRate: 18 });
  });

  it('B2CS groups by state and rate; a walk-in bill is within state', () => {
    const inter = g1.b2cs.find((r) => r.type === 'Inter-State');
    expect(inter).toMatchObject({ stateCode: '33', state: 'Tamil Nadu', taxRate: 12, taxable: 99.99, igst: 12, invoices: 1 });
    const intra = g1.b2cs.find((r) => r.type === 'Intra-State');
    expect(intra).toMatchObject({ state: 'Within State', taxRate: 0, taxable: 10, invoices: 1 });
  });

  it('totals are the server\'s; nothing is worked out at 18%', () => {
    expect(g1.totals).toEqual({ taxable: 251359.99, cgst: 109.25, sgst: 109.25, igst: 45012, cess: 0, invoiceValue: 296590.49, invoiceCount: 5 });
    expect(rateLabel(g1.b2b[0].taxRate, g1.b2b[0].rates)).toBe('Mixed');
    expect(rateLabel(g1.b2b[1].taxRate, g1.b2b[1].rates)).toBe('Not recorded');
  });

  it('unknown bills are counted from GSTR-3B\'s sets; rate-less invoices are flagged', () => {
    expect(g1.notRecorded).toEqual({ bills: 2, value: 540, invoicesWithoutRate: 1 });
  });

  it('HSN rows keep the server\'s split and add the total value', () => {
    expect(g1.hsn[1]).toEqual({ hsn: '1001', description: 'Rice', uqc: 'KGS', taxRate: 18, qty: 2,
      taxable: 200, cgst: 18, sgst: 18, igst: 0, totalValue: 236 });
    expect(g1.hsn[0].taxRate).toBeNull();
  });

  it('docs run from the first bill to the last', () => {
    expect(g1.docs[0]).toMatchObject({ from: 'B-1', to: 'INV/5', total: 5, net: 5 });
  });

  it('returns are one figure and one note line', () => {
    expect(g1.returns).toMatchObject({ count: 1, taxable: 100, tax: 18 });
    expect(g1.note).toBe('1 return in this period (₹118.00, GST ₹18.00) is not in the tables above; GSTR-3B 3.1 nets it.');
  });

  it('before the server answers every figure is zero and no rows are invented', () => {
    const g = gstr1FromServer(null);
    expect([g.b2b, g.b2cl, g.b2cs, g.hsn]).toEqual([[], [], [], []]);
    expect(g.totals.taxable).toBe(0);
    expect(g.note).toBe('');
  });
});

// get_gstr3b_outward's answer for a made-up month (shape as the SQL returns it,
// numbers as JSON numbers). Worked by hand.
const outward = {
  period_from: '2026-11-01', period_to: '2026-11-30', tax_mode: 'EXCLUSIVE', shop_state_set: true,
  section3_1: {
    a: { taxable: 3210.1, igst: 420, cgst: 47.26, sgst: 47.25, cess: 0 },
    b: { taxable: 0, igst: 0, cgst: 0, sgst: 0, cess: 0 },
    c: { taxable: 100, igst: 0, cgst: 0, sgst: 0, cess: 0 },
    d: { taxable: 0, igst: 0, cgst: 0, sgst: 0, cess: 0 },
    e: { taxable: 0, igst: 0, cgst: 0, sgst: 0, cess: 0 },
  },
  section3_2: [{ place_of_supply: 'Tamil Nadu', taxable: 1000, igst: 180, bills: 1 }],
  by_rate: [],
  counts: { bills: 13, bills_read: 2, bills_derived: 8, returns: 1, returns_counted: 1,
    stored_differs_from_lines: 0, cess_not_counted: 1, party_state_not_compared: 0 },
  saved_tax_no_rate: { bills: 1, taxable: 200, tax: 36, igst: 0, cgst: 18, sgst: 18 },
  unknown: {
    rate_not_recorded: { bills: 1, returns: 0, value: 100 },
    no_lines_no_tax: { bills: 1, returns: 0, value: 50 },
    gst_above_bill: { bills: 1, returns: 0, value: 50 },
  },
  no_gst_shop: { bills: 0, returns: 0, value: 0 },
};

// get_gstr3b_inward's answer for the same month. Worked by hand.
const inward = {
  period_from: '2026-11-01', period_to: '2026-11-30', registration: 'REGULAR',
  itc: { igst: 0, cgst: 90, sgst: 90, cess: 0 },
  itc_before_returns: { igst: 0, cgst: 99, sgst: 99 },
  ineligible: { igst: 0, cgst: 25, sgst: 25 },
  purchases: { bills: 3, lines: 3, value: 2320 },
  recorded: { bills: 2, lines: 2, value: 1730, taxable: 1500, igst: 0, cgst: 115, sgst: 115, tax: 230 },
  from_rate: { lines: 1, tax: 180 },
  not_recorded: { bills: 1, lines: 1, value: 590 },
  no_gstin: { bills: 1, lines: 1, tax: 50 },
  no_bill_no: { bills: 0, lines: 0, tax: 0 },
  returns: { count: 2, value: 1218, netted: 1, igst: 0, cgst: 9, sgst: 9, not_netted: 1, not_netted_value: 100 },
};

describe('GSTR-3B outward side comes from the server', () => {
  const g3b = buildGSTR3B(outward, inward);
  const a = g3b.section3_1[0];

  it('3.1 rows are the server\'s figures, as returned', () => {
    expect(a).toMatchObject({ row: '(a) Outward taxable supplies', taxable: 3210.1, integratedTax: 420, centralTax: 47.26, stateTax: 47.25, cess: 0 });
    expect(g3b.section3_1[2]).toMatchObject({ taxable: 100, integratedTax: 0, centralTax: 0, stateTax: 0 });
    expect(g3b.section3_1.slice(0, 5).map((r) => r.row[1])).toEqual(['a', 'b', 'c', 'd', 'e']);
  });

  it('3.2 is the server\'s inter-state unregistered rows', () => {
    expect(g3b.section3_2).toEqual([{ recipientType: 'Unregistered', placeOfSupply: 'Tamil Nadu', taxable: 1000, igst: 180 }]);
  });

  it('saved bill tax with no rate shows as an info row inside (a)', () => {
    const info = g3b.section3_1.find((r) => r.savedTaxIncluded);
    expect(info).toMatchObject({ info: true, bills: 1, taxable: 200, centralTax: 18, stateTax: 18, integratedTax: 0 });
    expect(info.row).toMatch(/1 bill$/);
    expect(g3b.notRecorded.sales.savedTaxIncluded).toEqual({ bills: 1, taxable: 200, tax: 36 });
  });

  it('no saved rate and no lines both read "rate not recorded", outside (a), no tax', () => {
    const nr = g3b.section3_1.find((r) => r.notRecorded);
    expect(nr).toMatchObject({ bills: 2, taxable: 150, integratedTax: 0, centralTax: 0, stateTax: 0 });
    expect(nr.row).toMatch(/Rate not recorded: 2 bills, not in 3.1\(a\)/);
    expect(g3b.notRecorded.sales).toMatchObject({ bills: 2, value: 150 });
  });

  it('gross tax and ITC; net is not worked out here without the server set-off', () => {
    expect(g3b.summary.grossTax).toBe(514.51);
    expect(g3b.summary.totalTurnover).toBe(3210.1);
    expect(g3b.summary.invoiceCount).toBe(13);
    expect(g3b.summary.totalITC).toBe(180);
    expect(g3b.summary.netTaxDue).toBeNull();
    expect(g3b.setoff.loaded).toBe(false);
    expect(g3b.section6_1.every((r) => r.taxPayable === null && r.paidInCash === null)).toBe(true);
  });

  it('one plain note says what is derived and what is left out', () => {
    expect(g3b.outwardNote).toBe(
      "GST on 8 bills is worked out from each line's saved rate; the bill saved no GST amount. "
      + '1 bill (₹50.00) left out: the GST on their lines is more than the bill. '
      + 'Cess is not counted on 1 bill with a cess rate.');
  });

  it('a shop that charges no GST says so', () => {
    const g = buildGSTR3B({ ...outward, section3_1: {}, counts: {}, unknown: {}, saved_tax_no_rate: {}, section3_2: [],
      no_gst_shop: { bills: 2, returns: 1, value: 130 } }, null);
    expect(g.section3_1[0]).toMatchObject({ taxable: 0, integratedTax: 0, centralTax: 0, stateTax: 0 });
    expect(g.outwardNote).toBe('This shop is set to charge no GST: 2 bills (₹130.00) are not in 3.1.');
  });

  it('never works GST out of sales: a sales list in its place gives nothing', () => {
    const g = buildGSTR3B([{ id: 'S1', items: [{ qty: 2, rate: 100, taxRate: 18 }] }], null);
    expect(g.summary.grossTax).toBe(0);
    expect(g.summary.totalTurnover).toBe(0);
    expect(g.section3_1.filter((r) => r.info || r.notRecorded)).toEqual([]);
  });

  it('before the server answers (or after it failed) every outward figure is zero, no rows invented', () => {
    const g = buildGSTR3B(null, null);
    expect(g.section3_1).toHaveLength(5);
    expect(g.section3_2).toEqual([]);
    expect(g.outwardNote).toBe('');
  });
});

describe('ITC comes from the server, as each purchase bill saved it', () => {
  const g3b = buildGSTR3B(null, inward);
  it('4(A) is before returns, 4(B) the returns, 4(C) the server\'s ITC; 4(D) its no-credit tax', () => {
    expect(g3b.section4[0]).toMatchObject({ centralTax: 99, stateTax: 99, integratedTax: 0 });
    expect(g3b.section4[1]).toMatchObject({ centralTax: 9, stateTax: 9, integratedTax: 0 });
    expect(g3b.section4[2]).toMatchObject({ centralTax: 90, stateTax: 90, integratedTax: 0 });
    expect(g3b.section4[3]).toMatchObject({ centralTax: 25, stateTax: 25, integratedTax: 0 });
    expect(g3b.summary.totalITC).toBe(180);
    expect(g3b.summary.ineligibleITC).toBe(50);
  });
  it('purchases with no GST saved claim nothing and are counted', () => {
    expect(g3b.notRecorded.purchases).toEqual({ bills: 1, value: 590 });
    expect(g3b.section4).toHaveLength(4);
    expect(g3b.inwardReminders.notRecorded).toMatchObject({ bills: 1, value: 590 });
  });
  it('one plain note for returns and claims the books cannot back', () => {
    expect(g3b.inwardNote).toBe(
      '1 purchase return in this period take ₹18.00 off the ITC above. '
      + '1 purchase return (₹100.00) returned bills with no GST saved, so nothing is taken off for them.');
    // No GSTIN is a section 4 reminder line now, with its supplier list.
    expect(g3b.inwardReminders.noGstin).toMatchObject({ bills: 1, tax: 50 });
  });
  it('before the server answers ITC is zero, nothing guessed', () => {
    const i = inwardFromServer(null);
    expect(i.itcByType).toEqual({ integratedTax: 0, centralTax: 0, stateTax: 0, cess: 0 });
    expect(i.notRecorded).toEqual({ bills: 0, value: 0 });
    expect(i.note).toBe('');
  });
});

describe('recordedRate', () => {
  it('recordedRate: 0 is a rate, blank is not', () => {
    expect(recordedRate(0)).toBe(0);
    expect(recordedRate('5')).toBe(5);
    expect(recordedRate(undefined, null, '')).toBeNull();
    expect(recordedRate('abc')).toBeNull();
  });
});

describe('GSTR-1 portal JSON', () => {
  it('one item per saved rate, never a default 18', () => {
    const g1 = gstr1FromServer(g1Server);
    const json = buildGSTR1PortalJSON(g1, { gstin: 'X', fp: '112026' });
    const itms = json.b2b[0].inv[0].itms;
    expect(itms.map((i) => i.itm_det.rt).sort((x, y) => x - y)).toEqual([5, 18]);
    expect(itms.find((i) => i.itm_det.rt === 5).itm_det).toMatchObject({ txval: 50, camt: 1.25, samt: 1.25 });
    expect(rateLabel(g1.b2b[0].taxRate, g1.b2b[0].rates)).toBe('Mixed');
  });
});

describe('purchase tax, as saved', () => {
  it('saved components win, then saved tax, then a saved rate', () => {
    expect(purchaseTax({ total_amount: 1120, cgst_amount: 60, sgst_amount: 60 })).toMatchObject({ recorded: true, cgst: 60, sgst: 60, igst: 0, taxable: 1000 });
    expect(purchaseTax({ total_amount: 1050, tax: 50 }, { interstate: true })).toMatchObject({ recorded: true, igst: 50, taxable: 1000 });
    expect(purchaseTax({ total_amount: 1050, tax_rate: 5 })).toMatchObject({ recorded: true, cgst: 25, sgst: 25 });
  });
  it('nothing saved: not recorded, no tax', () => {
    expect(purchaseTax({ total_amount: 1180 })).toMatchObject({ recorded: false, tax: 0, taxable: 1180, gross: 1180 });
  });
});

describe('GSTR-2B books', () => {
  it('bills with no saved tax are marked, not backed out at 18%, and not ITC at risk', () => {
    const books = buildBooksInvoices(purchases, suppliers, '32');
    expect(books.notRecorded).toBe(1);
    const b1 = books.arr.find((b) => b.inum === 'B1');
    expect(b1).toMatchObject({ itc: 180, cgst: 90, sgst: 90, notRecorded: false });
    const b2 = books.arr.find((b) => b.inum === 'B2');
    expect(b2).toMatchObject({ itc: 0, notRecorded: true });

    const twoB = [{ gstin: '32AAAAA0000A1Z5', inum: 'B1', taxable: 1000, itc: 180 }];
    const { rows, summary } = reconcile2BInvoices(books.arr, twoB);
    expect(rows.find((r) => r.inum === 'B1').status).toBe('MATCHED');
    expect(rows.find((r) => r.inum === 'B2').status).toBe('RATE NOT RECORDED');
    expect(summary).toMatchObject({ matched: 1, notRecorded: 1, missingIn2B: 0, atRiskItc: 0 });
  });
});

describe('2B books from tax saved on the line (20261201)', () => {
  const sup = [{ id: 'sK', name: 'Kerala supplier', gstin: '32AAAAA0000A1Z5' }];
  const saved = (over) => ({
    supplier_id: 'sK', total_amount: 1180, taxable_amount: 1000, tax_rate: 18,
    cgst_amount: 90, sgst_amount: 90, igst_amount: 0, itc_eligible: true, bill_no: 'X1', ...over,
  });

  it('2B books use the GSTIN saved on the bill and skip no-credit lines', () => {
    const { arr } = buildBooksInvoices([
      saved({ id: 'E', supplier_id: 'gone', supplier_gstin: '33BBBBB1111B1Z6', cgst_amount: 0, sgst_amount: 0, igst_amount: 180 }),
      saved({ id: 'F', itc_eligible: false, bill_no: 'X2' }),
    ], sup, '32');
    expect(arr).toHaveLength(1);
    expect(arr[0]).toMatchObject({ gstin: '33BBBBB1111B1Z6', inum: 'X1', taxable: 1000, igst: 180, itc: 180, notRecorded: false });
  });
});

describe('GSTR-2B match: no bill is lost on the way', () => {
  const G = '32AAAAA0000A1Z5';
  const sup = [{ id: 'sK', name: 'Kerala supplier', gstin: G }];
  const line = (id, bill_no, more) => ({
    id, supplier_id: 'sK', bill_no, total_amount: 1180, taxable_amount: 1000, tax_rate: 18,
    cgst_amount: 90, sgst_amount: 90, igst_amount: 0, itc_eligible: true, ...more,
  });
  const match = (lines, twoB = []) => reconcile2BInvoices(buildBooksInvoices(lines, sup, '32').arr, twoB);

  it('one bill typed as "inv 7" and "INV 7": both lines count, and it matches', () => {
    const { rows, summary } = match([line('A', 'inv 7'), line('B', 'INV 7')], [{ gstin: G, inum: 'INV7', taxable: 2000, itc: 360 }]);
    expect(rows).toHaveLength(1);
    expect(rows[0]).toMatchObject({ booksTaxable: 2000, booksItc: 360, diff: 0, status: 'MATCHED' });
    expect(summary).toMatchObject({ booksItc: 360, atRiskItc: 0 });
  });

  it('two bills without a number of one supplier: two rows, each with its credit', () => {
    const { rows, summary } = match([line('A', ''), line('B', null)]);
    expect(rows.map((r) => [r.inum, r.booksItc, r.status])).toEqual([['—', 180, 'MISSING IN 2B'], ['—', 180, 'MISSING IN 2B']]);
    expect(summary).toMatchObject({ booksItc: 360, missingIn2B: 2, atRiskItc: 360 });
  });

  it('a bill without a number is never matched with a 2B invoice that has none', () => {
    const { rows } = match([line('A', '')], [{ gstin: G, inum: '', taxable: 1000, itc: 180 }]);
    expect(rows.map((r) => r.status).sort()).toEqual(['MISSING IN 2B', 'MISSING IN BOOKS']);
  });

  it('two 2B invoices that differ only in leading zeros: neither credit is lost', () => {
    const { summary } = match([], [{ gstin: G, inum: '007', taxable: 1000, itc: 180 }, { gstin: G, inum: '7', taxable: 500, itc: 90 }]);
    expect(summary.b2bItc).toBe(270);
  });

  it('one of its lines has no tax saved: the bill is marked, as it is with one spelling', () => {
    const none = { taxable_amount: null, tax_rate: null, cgst_amount: null, sgst_amount: null, igst_amount: null };
    for (const lines of [[line('A', 'inv 7', none), line('B', 'INV 7')], [line('A', 'inv 7'), line('B', 'INV 7', none)], [line('A', 'INV 7'), line('B', 'INV 7', none)]]) {
      expect(match(lines).rows.map((r) => [r.status, r.booksItc])).toEqual([['RATE NOT RECORDED', 180]]);
    }
  });

  const bill = (inum, itc) => ({ gstin: G, inum, taxable: itc / 0.18, itc });
  const seen = (books, twoB) => reconcile2BInvoices(books, twoB).rows.map((r) => `${r.inum} ${r.booksItc} ${r.b2bItc} ${r.status}`).sort();

  it('two invoices that differ only in zeros: each with its own, so opposite errors do not cancel', () => {
    expect(seen([bill('7', 150), bill('07', 150)], [bill('7', 100), bill('07', 200)])).toEqual(['07 150 200 MISMATCH', '7 150 100 MISMATCH']);
    expect(seen([bill('7', 100), bill('07', 200)], [bill('07', 200), bill('7', 100)])).toEqual(['07 200 200 MATCHED', '7 100 100 MATCHED']);
  });

  it('what has no exact partner is matched by the loose rule, with what is left', () => {
    expect(seen([bill('7', 100), bill('inv 8', 50), bill('0 07', 200)], [bill('7', 100), bill('07', 200), bill('INV8', 50)]))
      .toEqual(['0 07 200 200 MATCHED', '7 100 100 MATCHED', 'inv 8 50 50 MATCHED']);
    expect(seen([bill('7', 100), bill('07', 200), bill('007', 30)], [bill('7', 100), bill('07', 200)]))
      .toEqual(['007 30 0 MISSING IN 2B', '07 200 200 MATCHED', '7 100 100 MATCHED']);
  });

  it('the file has one invoice: lines typed in two ways are that one, also when one spelling is exact', () => {
    expect(seen([bill('inv 7', 180), bill('INV 7', 180)], [bill('INV 7', 360)])).toEqual(['inv 7 360 360 MATCHED']);
  });

  it('a bill numbered with zeros only matches itself, and not one without a number', () => {
    expect(seen([bill('0', 100)], [bill('0', 100)])).toEqual(['0 100 100 MATCHED']);
    expect(seen([bill('000', 100)], [bill('0', 100)])).toEqual(['000 100 100 MATCHED']);
    expect(seen([bill('', 100)], [bill('0', 100)])).toEqual(['0 0 100 MISSING IN BOOKS', '— 100 0 MISSING IN 2B']);
  });

  it('the bills handed in are left as they are', () => {
    const books = buildBooksInvoices([line('A', 'inv 7'), line('B', 'INV 7')], sup, '32').arr;
    const before = structuredClone(books); reconcile2BInvoices(books, []);
    expect(books).toEqual(before);
  });
});

// The server's get_gstr3b_setoff answer for the fixture above (Sec 49 / Rule 88A):
// CGST credit 90 pays CGST 47.26, the spare 42.74 goes to IGST; SGST credit 90
// pays SGST 47.25, the spare 42.75 goes to IGST. IGST cash 420 - 85.49 = 334.51.
const serverSetoff = {
  rule: 'sec49_rule88a',
  liability: { igst: 420, cgst: 47.26, sgst: 47.25, cess: 0 },
  credit: { igst: 0, cgst: 90, sgst: 90, cess: 0 },
  paid_via_itc: { igst: 85.49, cgst: 47.26, sgst: 47.25, cess: 0 },
  itc_used: { igst: 0, cgst: 90, sgst: 90, cess: 0 },
  cash: { igst: 334.51, cgst: 0, sgst: 0, cess: 0 },
  cash_total: 334.51,
  leftover: { igst: 0, cgst: 0, sgst: 0, cess: 0 },
  leftover_total: 0,
};

describe('net tax to pay is the server set-off, read once', () => {
  it('setoffFromServer maps every head, text figures and missing heads included', () => {
    const s = setoffFromServer({ ...serverSetoff, cash: { igst: '334.51', cgst: 0, sgst: 0 } });
    expect(s.loaded).toBe(true);
    expect(s.cash).toEqual({ igst: 334.51, cgst: 0, sgst: 0, cess: 0 });
    expect(s.viaItc.igst).toBe(85.49);
    expect(s.itcUsed).toEqual({ igst: 0, cgst: 90, sgst: 90, cess: 0 });
  });

  it('no answer, or an answer without cash, is not loaded (no local sum in its place)', () => {
    for (const bad of [null, undefined, {}, 'x', { liability: {} }]) {
      const s = setoffFromServer(bad);
      expect(s.loaded).toBe(false);
      expect(s.cashTotal).toBeNull();
    }
  });

  const g = buildGSTR3B(outward, inward, serverSetoff);

  it('tile figure = server cash_total, not liability minus ITC', () => {
    expect(g.summary.netTaxDue).toBe(334.51);
    expect(g.summary.creditCarriedForward).toBe(0);
  });

  it('6.1 rows: tax payable = 3.1 tax; via ITC + cash adds up per head', () => {
    const [i, c, s, x] = g.section6_1;
    expect(i).toMatchObject({ taxPayable: 420, paidThroughITC: 85.49, paidInCash: 334.51 });
    expect(c).toMatchObject({ taxPayable: 47.26, paidThroughITC: 47.26, paidInCash: 0 });
    expect(s).toMatchObject({ taxPayable: 47.25, paidThroughITC: 47.25, paidInCash: 0 });
    expect(x).toMatchObject({ taxPayable: 0, paidThroughITC: 0, paidInCash: 0 });
    for (const r of g.section6_1) expect(Math.round((r.paidThroughITC + r.paidInCash) * 100)).toBe(Math.round(r.taxPayable * 100));
  });

  it('leftover credit is carried forward, never cash below zero', () => {
    const spare = { ...serverSetoff, cash: { igst: 0, cgst: 0, sgst: 0, cess: 0 }, cash_total: 0,
      leftover: { igst: 0, cgst: 60.49, sgst: 0, cess: 0 }, leftover_total: 60.49 };
    const g2 = buildGSTR3B(outward, inward, spare);
    expect(g2.summary.netTaxDue).toBe(0);
    expect(g2.summary.creditCarriedForward).toBe(60.49);
    expect(g2.setoff.itcClosing.cgst).toBe(60.49);
  });
});

describe('ITC ledger: Utilised is the credit used out of each head (server itc_used)', () => {
  const byHead = (rows, f) => Object.fromEntries(rows.map((r) => [r.key, r[f]]));

  it('closing = server leftover per head when opening is 0', () => {
    // Fixture above: CGST/SGST credit 90 each (99 availed, 9 reversed).
    // Server: CGST tax 47.26 + 42.74 to IGST; SGST tax 47.25 + 42.75 to IGST.
    const g = buildGSTR3B(outward, inward, serverSetoff);
    const rows = buildItcLedger(g);
    expect(byHead(rows, 'utilised')).toEqual({ igst: 0, cgst: 90, sgst: 90, cess: 0 });
    expect(byHead(rows, 'closing')).toEqual(g.setoff.itcClosing);

    // Credit left over: SGST credit 90 pays only 29.51 of tax, 60.49 carried.
    const spare = { ...serverSetoff,
      itc_used: { igst: 0, cgst: 90, sgst: 29.51, cess: 0 },
      leftover: { igst: 0, cgst: 0, sgst: 60.49, cess: 0 }, leftover_total: 60.49 };
    const g2 = buildGSTR3B(outward, inward, spare);
    const rows2 = buildItcLedger(g2);
    expect(byHead(rows2, 'closing')).toEqual({ igst: 0, cgst: 0, sgst: 60.49, cess: 0 });
    expect(byHead(rows2, 'closing')).toEqual(g2.setoff.itcClosing);
  });

  it('IGST credit paying CGST/SGST counts under IGST; nothing goes negative', () => {
    // Tax IGST 50, CGST 100, SGST 100. Credit IGST 200, CGST 10, SGST 10.
    // Rule 88A: IGST credit pays IGST 50, then CGST 90 and SGST 60.
    const g = {
      section4: [{ integratedTax: 200, centralTax: 10, stateTax: 10, cess: 0 }, {}],
      setoff: setoffFromServer({
        liability: { igst: 50, cgst: 100, sgst: 100, cess: 0 },
        paid_via_itc: { igst: 50, cgst: 100, sgst: 70, cess: 0 },
        itc_used: { igst: 200, cgst: 10, sgst: 10, cess: 0 },
        cash: { igst: 0, cgst: 0, sgst: 30, cess: 0 }, cash_total: 30,
        leftover: { igst: 0, cgst: 0, sgst: 0, cess: 0 }, leftover_total: 0,
      }),
    };
    const rows = buildItcLedger(g);
    expect(byHead(rows, 'utilised')).toEqual({ igst: 200, cgst: 10, sgst: 10, cess: 0 });
    expect(byHead(rows, 'closing')).toEqual({ igst: 0, cgst: 0, sgst: 0, cess: 0 });
    // Keyed by tax paid (the old way) CGST would close at 10 - 100 = -90.
    expect(rows.every((r) => r.closing >= 0)).toBe(true);
  });

  it('more credit reversed than claimed: the excess is owed as tax, the closing is the server\'s 0, not below 0', () => {
    // CGST credit claimed 100, returned 120, CGST tax 50. gst_setoff: owed 50 + 20 = 70, all cash, 0 carried.
    const g = {
      section4: [{ integratedTax: 0, centralTax: 100, stateTax: 0, cess: 0 }, { integratedTax: 0, centralTax: 120, stateTax: 0, cess: 0 }],
      setoff: setoffFromServer({
        liability: { igst: 0, cgst: 70, sgst: 0, cess: 0 },
        paid_via_itc: { igst: 0, cgst: 0, sgst: 0, cess: 0 },
        itc_used: { igst: 0, cgst: 0, sgst: 0, cess: 0 },
        cash: { igst: 0, cgst: 70, sgst: 0, cess: 0 }, cash_total: 70,
        leftover: { igst: 0, cgst: 0, sgst: 0, cess: 0 }, leftover_total: 0,
        reversal_owed: { igst: 0, cgst: 20, sgst: 0, cess: 0 },
      }),
    };
    const rows = buildItcLedger(g);
    expect(byHead(rows, 'closing')).toEqual(g.setoff.itcClosing);
    expect(byHead(rows, 'owed')).toEqual({ igst: 0, cgst: 20, sgst: 0, cess: 0 });
    for (const r of rows) expect(r.opening + r.availed - r.reversed + r.owed - r.utilised).toBe(r.closing);
  });

  it('before the server set-off loads (or when it failed): Utilised and Closing are null, no local figure', () => {
    const rows = buildItcLedger(buildGSTR3B(outward, inward, null));
    expect(rows.every((r) => r.utilised === null && r.closing === null)).toBe(true);
    expect(byHead(rows, 'availed')).toMatchObject({ cgst: 99, sgst: 99 });
  });
});
