import { describe, it, expect } from 'vitest';
import {
  documentGst, documentFinalTotal, documentPaidNow, estimateGrandTotal, panelTotal, panelBalance, lineAmount, documentDiscountTotal,
} from './documentTotals';
import { invoiceOnlyRow, invoiceOnlyPrintBill } from './invoiceOnly';
import { buildInvoicePrintData, lineName } from './invoicePrintData';

/**
 * The figures below were taken from the builder BEFORE the redesign moved its
 * totals into lib/documentTotals. They must not move: each is what a saved
 * document carries.
 */
const SHOP = 'Karnataka';
const CARTS = {
  intraExclusive: {
    lines: [
      { qty: 4, rate: 2150, disc: 0, taxRate: 5, hsn: '1006' },
      { qty: 3, rate: 2350, disc: 0, taxRate: 5, hsn: '1512' },
      { qty: 30, rate: 168, disc: 0, taxRate: 0, hsn: '0713' },
      { qty: 10, rate: 115, disc: 0, taxRate: 18, hsn: '3402' },
    ],
    state: 'Karnataka', gstOn: true, mode: 'EXCLUSIVE', charges: '', disc: '',
    want: { taxable: 21840, cgst: 494.75, sgst: 494.75, igst: 0, roundOff: 0.5, grandTotal: 22830, final: 22830, est: 22830, shown: 22830 },
  },
  interstateWithChargesAndDiscount: {
    lines: [
      { qty: 3, rate: 145, disc: 0, taxRate: 5 },
      { qty: 2, rate: 76, disc: 10, taxRate: 18 },
    ],
    state: 'Kerala', gstOn: true, mode: 'EXCLUSIVE', charges: '50', disc: '12.5',
    want: { taxable: 571.8, cgst: 0, sgst: 0, igst: 46.37, roundOff: -0.17, grandTotal: 618, final: 655.5, est: 655.5, shown: 655.5 },
  },
  inclusiveWithCharges: {
    lines: [
      { qty: 10, rate: 2150, disc: 0, taxRate: 5 },
      { qty: 20, rate: 115, disc: 5, taxRate: 18 },
    ],
    state: 'Karnataka', gstOn: true, mode: 'INCLUSIVE', charges: '1000', disc: '',
    want: { taxable: 22327.89, cgst: 678.56, sgst: 678.56, igst: 0, roundOff: 0, grandTotal: 23685, final: 24685, est: 24685, shown: 24685 },
  },
  nonGstChallan: {
    lines: [
      { qty: 8, rate: 420, disc: 0, taxRate: 5 },
      { qty: 24, rate: 145.5, disc: 2.5, taxRate: 5 },
    ],
    state: 'Karnataka', gstOn: false, mode: 'EXCLUSIVE', charges: '', disc: '100',
    // Changed on purpose (28 Nov 2026). A non-GST document's Total and saved
    // grand_total used to start from the subtotal, before line discounts:
    // 6,852 - 100 = 6,752, ignoring the 2.5% off line 2. Now it is totalled
    // from the lines after line discounts, as a GST document is: 6,764.70 - 100.
    // Then (28 Nov 2026, later) rounded to the rupee as an invoice is: the
    // Round off row's +0.30 now reaches the total, 6,765 - 100 = 6,665.
    want: { taxable: 6764.7, cgst: 0, sgst: 0, igst: 0, roundOff: 0.3, grandTotal: 6765, final: 6665, est: 6665, shown: 6665 },
  },
  // Non-GST with no line discount: rounded to the rupee (99.90 + 0.10 round
  // off + 20 - 10 = 110; was 109.90 before the challan was rounded).
  nonGstNoLineDiscount: {
    lines: [{ qty: 3, rate: 33.3, disc: 0, taxRate: 5 }],
    state: 'Karnataka', gstOn: false, mode: 'EXCLUSIVE', charges: '20', disc: '10',
    want: { taxable: 99.9, cgst: 0, sgst: 0, igst: 0, roundOff: 0.1, grandTotal: 100, final: 110, est: 110, shown: 110 },
  },
  discountAboveTotal: {
    lines: [{ qty: 1.5, rate: 99.99, disc: 0, taxRate: 12 }],
    state: '', gstOn: true, mode: 'EXCLUSIVE', charges: '', disc: '500',
    want: { taxable: 149.98, cgst: 9, sgst: 9, igst: 0, roundOff: 0.02, grandTotal: 168, final: 0, est: 0, shown: 0 },
  },
};

describe('document totals stay what the builder computed before the redesign', () => {
  for (const [name, c] of Object.entries(CARTS)) {
    it(name, () => {
      const gst = documentGst(c.lines, c.gstOn, SHOP, c.state, c.mode);
      expect(gst.taxable).toBe(c.want.taxable);
      expect(gst.cgst).toBe(c.want.cgst);
      expect(gst.sgst).toBe(c.want.sgst);
      expect(gst.igst).toBe(c.want.igst);
      expect(gst.roundOff).toBe(c.want.roundOff);
      expect(gst.grandTotal).toBe(c.want.grandTotal);
      const final = documentFinalTotal(gst, c.charges, c.disc);
      expect(final).toBe(c.want.final);
      expect(estimateGrandTotal(c.gstOn, gst, final, c.charges, c.disc)).toBe(c.want.est);
      expect(panelTotal(gst, c.gstOn, c.charges, c.disc)).toBe(c.want.shown);
    });
  }

  it('a missing party state is read as no state', () => {
    const a = documentGst(CARTS.intraExclusive.lines, true, SHOP, undefined, 'EXCLUSIVE');
    const b = documentGst(CARTS.intraExclusive.lines, true, SHOP, '', 'EXCLUSIVE');
    expect(a).toEqual(b);
  });

  it('paid now is the total when marked paid, else what was typed', () => {
    expect(documentPaidNow(true, 22830, '500')).toBe(22830);
    expect(documentPaidNow(false, 22830, '500')).toBe(500);
    expect(documentPaidNow(false, 22830, '')).toBe(0);
  });

  it('balance and line amount', () => {
    expect(panelBalance(655.5, '200')).toBe(455.5);
    expect(panelBalance(100, '250')).toBe(0);
    expect(lineAmount({ qty: 2, rate: 76, disc: 10 })).toBeCloseTo(136.8, 10);
    expect(lineAmount({ qty: '', rate: 76, disc: '' })).toBe(0);
  });
});

// Owner report, Dec 2026: an invoice made with "Invoice only" printed
// "Unnamed Product" for a product picked from the list. gst.items is what
// Invoice only (and quotation, proforma, challan) saves as its lines; it
// dropped the name and product id, so the saved row had none to print.

describe('saved document lines keep the picked product', () => {
  const picked = [
    { uid: 'p1-1', productId: 'p1', name: 'Basmati Rice 5kg', hsn: '1006', qty: 2, rate: 450, disc: 0, taxRate: 5 },
    { uid: 'MB-1-1', productId: null, name: 'Typed line', hsn: '', qty: 1, rate: 100, disc: 0, taxRate: 0 },
  ];

  it('gst.items carries each line\'s name and product id', () => {
    const g = documentGst(picked, true, 'Kerala', 'Kerala', 'EXCLUSIVE');
    expect(g.items.map((i) => i.name)).toEqual(['Basmati Rice 5kg', 'Typed line']);
    expect(g.items.map((i) => i.productId)).toEqual(['p1', null]);
  });

  it('an Invoice only row saved from gst.items prints the product name, not Unnamed Product', () => {
    const g = documentGst(picked, true, 'Kerala', 'Kerala', 'EXCLUSIVE');
    const saved = { id: 'E1', doc_type: 'MANUAL_INVOICE', status: 'ACCEPTED', estimate_number: 'MB-0001', items: g.items, grand_total: g.grandTotal };
    const data = buildInvoicePrintData({ invoice: invoiceOnlyPrintBill(invoiceOnlyRow(saved)), business: { state: 'Kerala' } });
    expect(data.lines.map((l) => l.name)).toEqual(['Basmati Rice 5kg', 'Typed line']);
  });

  it('the figures are unchanged by carrying the name', () => {
    const withName = documentGst(picked, true, 'Kerala', 'Kerala', 'EXCLUSIVE');
    const without = documentGst(picked.map(({ name: _name, productId: _productId, ...l }) => l), true, 'Kerala', 'Kerala', 'EXCLUSIVE');
    expect({ ...withName, items: undefined }).toEqual({ ...without, items: undefined });
  });

  it('reads older name keys; a line saved with no name still prints the fallback', () => {
    expect(lineName({ productName: 'Sugar' })).toBe('Sugar');
    expect(lineName({ product_name: 'Salt' })).toBe('Salt');
    expect(lineName({ name: '  ' })).toBe('Unnamed Product');
    expect(lineName({ qty: 1, rate: 10 })).toBe('Unnamed Product');
  });
});

describe('discount_total of a quotation, proforma, challan or invoice-only bill', () => {
  it('the line discounts and the bill discount, both', () => {
    const lines = [{ qty: 2, rate: 100, disc: 10, taxRate: 18 }, { qty: 1, rate: 50, disc: 0, taxRate: 5 }];
    for (const gstOn of [true, false]) {
      const gst = documentGst(lines, gstOn, 'Kerala', 'Kerala', 'EXCLUSIVE');
      expect(documentDiscountTotal(gst, '15')).toBe(35); // was 15
      expect(documentDiscountTotal(gst, '')).toBe(20); // was 0
    }
  });
});
