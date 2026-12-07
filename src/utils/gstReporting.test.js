import { describe, it, expect } from 'vitest';
import {
  buildGSTR1, buildGSTR3B, buildTaxLinesFromSale, buildGSTR1PortalJSON,
  purchaseTax, buildBooksInvoices, reconcile2BInvoices, recordedRate, rateLabel,
} from './gstReporting';

// A fixed sample, worked by hand. Names and GSTINs are made up.
const businessState = 'KERALA';
const clients = [
  { id: 'c1', name: 'Buyer One', gstin: '32ABCDE1234F1Z5', state: 'KERALA' },   // registered, same state
  { id: 'c2', name: 'Buyer Two', state: 'TAMIL NADU' },                         // unregistered, other state
];
const sales = [
  // 2 x 100 @ 18% + 1 x 50 @ 5%, intra: tax 36 + 2.50
  { id: 'S1', date: '2026-11-03', customerInfo: { id: 'c1' }, items: [
    { qty: 2, rate: 100, taxRate: 18, hsn: '1001' },
    { qty: 1, rate: 50, taxRate: 5, hsn: '1002' },
  ] },
  // 3 x 33.33 @ 12%, inter: IGST 11.9988 -> 12.00
  { id: 'S2', date: '2026-11-10', customerInfo: { id: 'c2' }, items: [{ qty: 3, rate: 33.33, taxRate: 12 }] },
  // a real 0% line
  { id: 'S3', date: '2026-11-12', items: [{ qty: 1, rate: 10, taxRate: 0 }] },
  // NO rate saved: must not be taxed at 18% and must not reach the totals
  { id: 'S4', date: '2026-11-20', totalAmount: 500, tax: 0, items: [{ qty: 1, rate: 500 }] },
];
const invoices = [
  // A formal invoice with SAVED CGST/SGST: filed as saved.
  { id: 'I1', sale_id: 'X1', client_id: 'c1', invoice_number: 'INV-1', invoice_date: '2026-11-15',
    taxable_amount: 1000, cgst_amount: 90, sgst_amount: 90, igst_amount: 0, grand_total: 1180,
    items: [{ qty: 1, rate: 1000, taxRate: 18 }] },
];
const suppliers = [
  { id: 'sup1', name: 'Supplier One', gstin: '32AAAAA0000A1Z5' },
  { id: 'sup2', name: 'Supplier Two' }, // unregistered
];
const purchases = [
  { id: 'P1', supplier_id: 'sup1', total_amount: 1180, tax_rate: 18, bill_no: 'B1' }, // 180 backed out of a saved rate
  { id: 'P2', supplier_id: 'sup1', total_amount: 590, bill_no: 'B2' },               // nothing saved
  { id: 'P3', supplier_id: 'sup2', total_amount: 550, tax: 50 },                      // unregistered: ineligible
];

const taxOf = (l) => l.cgst + l.sgst + l.igst;
const r2 = (n) => Math.round(n * 100) / 100;

describe('GSTR-1 on the fixed sample', () => {
  const g1 = buildGSTR1(sales, { businessState, clients, invoices });

  it('tax equals the sum of each invoice\'s tax', () => {
    const sumInvoices = r2(g1.lines.reduce((s, l) => s + taxOf(l), 0));
    expect(r2(g1.totals.cgst + g1.totals.sgst + g1.totals.igst)).toBe(sumInvoices);
    expect(sumInvoices).toBe(230.5); // 38.50 + 12.00 + 0 + 180
  });

  it('heads are the saved and line figures, not 18% of anything', () => {
    expect(g1.totals.taxable).toBe(1359.99);  // 250 + 99.99 + 10 + 1000
    expect(g1.totals.cgst).toBe(109.25); // 19.25 + 90
    expect(g1.totals.sgst).toBe(109.25);
    expect(g1.totals.igst).toBe(12);
  });

  it('the bill with no saved rate is counted apart, value shown, no tax', () => {
    expect(g1.notRecorded).toMatchObject({ bills: 1, lines: 1, value: 500, savedTax: 0 });
    const s4 = g1.lines.find((l) => l.saleId === 'S4');
    expect(s4.byRate).toEqual([]);
    expect(taxOf(s4)).toBe(0);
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

describe('GSTR-3B outward side comes from the server', () => {
  const g3b = buildGSTR3B(outward, purchases, [], { businessState, suppliers });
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

  it('gross tax, ITC and net payable per head', () => {
    expect(g3b.summary.grossTax).toBe(514.51);
    expect(g3b.summary.totalTurnover).toBe(3210.1);
    expect(g3b.summary.invoiceCount).toBe(13);
    expect(g3b.summary.totalITC).toBe(180);
    // IGST 420; CGST 47.26 - 90 -> 0; SGST 47.25 - 90 -> 0 (set-off is a separate step)
    expect(g3b.summary.netTaxDue).toBe(420);
  });

  it('one plain note says what is derived and what is left out', () => {
    expect(g3b.outwardNote).toBe(
      "GST on 8 bills is worked out from each line's saved rate; the bill saved no GST amount. "
      + '1 bill (₹50.00) left out: the GST on their lines is more than the bill. '
      + 'Cess is not counted on 1 bill with a cess rate.');
  });

  it('a shop that charges no GST says so', () => {
    const g = buildGSTR3B({ ...outward, section3_1: {}, counts: {}, unknown: {}, saved_tax_no_rate: {}, section3_2: [],
      no_gst_shop: { bills: 2, returns: 1, value: 130 } }, [], [], { businessState });
    expect(g.section3_1[0]).toMatchObject({ taxable: 0, integratedTax: 0, centralTax: 0, stateTax: 0 });
    expect(g.outwardNote).toBe('This shop is set to charge no GST: 2 bills (₹130.00) are not in 3.1.');
  });

  it('never works GST out of sales: a sales list in its place gives nothing', () => {
    const g = buildGSTR3B(sales, [], [], { businessState });
    expect(g.summary.grossTax).toBe(0);
    expect(g.summary.totalTurnover).toBe(0);
    expect(g.section3_1.filter((r) => r.info || r.notRecorded)).toEqual([]);
  });

  it('before the server answers (or after it failed) every outward figure is zero, no rows invented', () => {
    const g = buildGSTR3B(null, [], [], { businessState });
    expect(g.section3_1).toHaveLength(5);
    expect(g.section3_2).toEqual([]);
    expect(g.outwardNote).toBe('');
  });
});

describe('ITC on the fixed sample', () => {
  const g3b = buildGSTR3B(null, purchases, [], { businessState, suppliers });
  it('ITC is the tax saved on registered-supplier bills only', () => {
    const net = g3b.section4[2];
    expect(net).toMatchObject({ centralTax: 90, stateTax: 90, integratedTax: 0 });
    expect(g3b.summary.totalITC).toBe(180);
    expect(g3b.summary.ineligibleITC).toBe(50);
    expect(g3b.notRecorded.purchases).toEqual({ bills: 1, value: 590 });
    expect(g3b.section4.find((r) => r.notRecorded).row).toMatch(/1 purchase, no ITC taken/);
  });
});

describe('sale lines use the saved rate', () => {
  it('no lines and no rate: value and saved tax are reported, nothing is invented', () => {
    const l = buildTaxLinesFromSale({ id: 'Z', subtotal: 1000, tax: 50, totalAmount: 1050 }, { businessState });
    expect(l.taxable).toBe(0);
    expect(taxOf(l)).toBe(0);
    expect(l.notRecorded).toEqual({ value: 1000, lines: 1, savedTax: 50 });
    expect(l.byRate).toEqual([]);
  });

  it('a mixed bill files its rated lines and counts the rest', () => {
    const l = buildTaxLinesFromSale({ id: 'M', items: [{ qty: 1, rate: 100, taxRate: 12 }, { qty: 2, rate: 25 }] }, { businessState });
    expect(l.taxable).toBe(100);
    expect(l.cgst).toBe(6);
    expect(l.notRecorded).toMatchObject({ value: 50, lines: 1 });
  });

  it('INCLUSIVE prices hold the tax already', () => {
    const l = buildTaxLinesFromSale({ id: 'N', items: [{ qty: 1, rate: 118, taxRate: 18 }] }, { businessState, taxMode: 'INCLUSIVE' });
    expect(l.taxable).toBe(100);
    expect(l.cgst + l.sgst).toBe(18);
  });

  it('NONE files no tax and nothing is "not recorded"', () => {
    const l = buildTaxLinesFromSale({ id: 'O', items: [{ qty: 1, rate: 100 }] }, { businessState, taxMode: 'NONE' });
    expect(taxOf(l)).toBe(0);
    expect(l.notRecorded).toBeNull();
  });

  it('recordedRate: 0 is a rate, blank is not', () => {
    expect(recordedRate(0)).toBe(0);
    expect(recordedRate('5')).toBe(5);
    expect(recordedRate(undefined, null, '')).toBeNull();
    expect(recordedRate('abc')).toBeNull();
  });
});

describe('formal invoices', () => {
  it('saved amounts are filed even when items carry no rate; rate shows as not recorded', () => {
    const g1 = buildGSTR1([], { businessState, clients, invoices: [{ ...invoices[0], items: [{ qty: 1, rate: 1000 }] }] });
    expect(g1.totals.cgst).toBe(90);
    expect(g1.b2b[0].taxRate).toBeNull();
    expect(rateLabel(g1.b2b[0].taxRate, g1.b2b[0].rates)).toBe('Not recorded');
    expect(g1.notRecorded.invoicesWithoutRate).toBe(1);
  });
});

describe('GSTR-1 portal JSON', () => {
  it('one item per saved rate, never a default 18', () => {
    const g1 = buildGSTR1([sales[0]], { businessState, clients });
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

describe('purchase tax saved on the line (20261201)', () => {
  const sup = [{ id: 'sK', name: 'Kerala supplier', gstin: '32AAAAA0000A1Z5' }];
  const saved = (over) => ({
    supplier_id: 'sK', total_amount: 1180, taxable_amount: 1000, tax_rate: 18,
    cgst_amount: 90, sgst_amount: 90, igst_amount: 0, itc_eligible: true, bill_no: 'X1', ...over,
  });

  it('ITC is the saved split on an eligible line', () => {
    const g = buildGSTR3B([], [saved({ id: 'A' })], [], { businessState, suppliers: sup });
    expect(g.section4[0]).toMatchObject({ centralTax: 90, stateTax: 90, integratedTax: 0 });
    expect(g.notRecorded.purchases.bills).toBe(0);
  });

  it('a line the server saved as no credit is ineligible, by its own head', () => {
    const g = buildGSTR3B([], [
      saved({ id: 'B', itc_eligible: false }),
      saved({ id: 'C', itc_eligible: false, cgst_amount: 0, sgst_amount: 0, igst_amount: 180 }),
    ], [], { businessState, suppliers: sup });
    expect(g.summary.totalITC).toBe(0);
    expect(g.summary.ineligibleITC).toBe(360);
    expect(g.section4[3]).toMatchObject({ integratedTax: 180, centralTax: 90, stateTax: 90 });
  });

  it('old lines with nothing saved still read "rate not recorded"', () => {
    const g = buildGSTR3B([], [{ id: 'D', supplier_id: 'sK', total_amount: 500 }], [], { businessState, suppliers: sup });
    expect(g.notRecorded.purchases).toEqual({ bills: 1, value: 500 });
    expect(g.summary.totalITC).toBe(0);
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

describe('GSTR-1: a sale with no rate but a saved tax amount', () => {
  const nrSales = [
    // intra-state, whole bill unrated, tax saved: 3.1(a) gets 1000 + 90 + 90
    { id: 'T1', date: '2026-11-05', totalAmount: 1180, tax: 180, items: [{ qty: 1, rate: 1000 }] },
    // inter-state client, no lines at all, tax saved: IGST 50 on 1000
    { id: 'T2', date: '2026-11-06', customerInfo: { id: 'c2' }, subtotal: 1000, totalAmount: 1050, tax: 50 },
    // unrated and no tax saved: stays out
    { id: 'T3', date: '2026-11-07', totalAmount: 300, tax: 0, items: [{ qty: 1, rate: 300 }] },
    // a mixed bill: its saved tax cannot be apportioned, so the unrated line stays out
    { id: 'T4', date: '2026-11-08', totalAmount: 168, tax: 18, items: [{ qty: 1, rate: 100, taxRate: 18 }, { qty: 1, rate: 50 }] },
  ];
  it('GSTR-1 is unchanged: those bills are still not in its rate tables', () => {
    const g1 = buildGSTR1(nrSales, { businessState, clients });
    expect(g1.totals).toMatchObject({ taxable: 100, cgst: 9, sgst: 9, igst: 0 });
  });
});
