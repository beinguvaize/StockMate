import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

/**
 * Print faults (Dec 2026), rendered. Sample data is made up.
 *   1. An invoice raised from a discounted bill prints the discount and the
 *      GST by the bill's rule, adding up to the stored total, in every layout
 *      (classic, modern / compact / letterhead, the four models, the receipt).
 *   2. CGST + SGST add up to the GST the total holds (odd paisa on CGST).
 *   3. The classic invoice's GST label does not name the first line's rate on
 *      a bill with mixed rates.
 *   4. A figure that rounds to zero prints 0.00, never -0.00.
 */
vi.mock('react-dom', async (importOriginal) => ({ ...(await importOriginal()), createPortal: (el) => el }));
globalThis.React = React;

const { default: InvoiceTemplate } = await import('./InvoiceTemplate');
const { default: POSReceipt } = await import('./POSReceipt');
const { default: BillPane } = await import('../../pages/sales/components/pos/BillPane');
const { computePosTotals, totalsRows, totalsNote } = await import('../../pages/sales/lib/posTotals');
const { withSaleDiscount, invoiceDiscountTotals } = await import('../../lib/invoiceBillDiscount');
const { hydrateInvoicesFromSales } = await import('../../lib/saleLines');
const { formatCurrency, noNegZero } = await import('../../lib/utils');
const { formatINR } = await import('../../lib/gstEngine');
const { amt } = await import('../../lib/invoicePrintData');

const SHOP = { name: 'Sample Traders', state: 'Karnataka', gst_no: '29AAAAA0000A1Z5', tax_mode: 'EXCLUSIVE' };
const CLIENT = { id: 'c1', name: 'Test Buyer', state: 'Karnataka' };
const text = (html) => html.replace(/<[^>]+>/g, '|').replace(/&#x27;/g, "'").replace(/\|+/g, '|');

// The bill of PR 358: 1440.00 of goods, 550 off, GST after the discount.
const LINES = [
  { name: 'Item one', quantity: 1, price: 1320, taxRate: 5 },
  { name: 'Item two', quantity: 1, price: 35, taxRate: 5 },
  { name: 'Item three', quantity: 1, price: 85, taxRate: 18 },
];
const saleOf = (taxMode, gstAfterDiscount = true) => {
  const t = computePosTotals(LINES, { taxMode, discount: '550' });
  // An old-rule bill (GST on the full lines, discount after it).
  // GST on the full lines: 1320 x 5% + 35 x 5% + 85 x 18% = 83.05.
  const total = gstAfterDiscount ? Math.round(t.total * 100) / 100 : 973.05;
  return { id: 's9', discount: 550, gst_after_discount: gstAfterDiscount, delivery_method: 'PICKUP', totalAmount: total, items: LINES };
};
// The automatic invoice as process_sale writes it: total, lines, sale_id, no tax or discount columns.
const autoInvoice = (sale) => ({
  id: `INV-${sale.id}`, invoice_number: 'INV-0009', sale_id: sale.id, invoice_date: '2026-12-10', client_id: 'c1',
  grand_total: sale.totalAmount, paid_amount: sale.totalAmount, payment_status: 'PAID', items: sale.items,
  taxable_amount: 0, tax_total: 0, cgst_amount: 0, sgst_amount: 0, igst_amount: 0, discount_total: 0, round_off: 0,
});

/** The printed totals between the lines and the total, as label=value pairs. */
const figure = (s) => Math.round(parseFloat(String(s).replace(/[^0-9.]/g, '')) * 100);

describe('1. an invoice raised from a discounted bill', () => {
  const sale = saleOf('EXCLUSIVE');
  const inv = withSaleDiscount(autoInvoice(sale), sale);

  it('the Invoices page gets the bill discount on the invoice (hydrateInvoicesFromSales), in memory only', () => {
    const [h] = hydrateInvoicesFromSales([autoInvoice(sale)], [sale]);
    expect(h).toMatchObject({ sale_discount: 550, sale_gst_after_discount: true, sale_is_delivery: false, discount_total: 0 });
    // no discount on the bill: the invoice is left as it was
    const [plain] = hydrateInvoicesFromSales([autoInvoice({ ...sale, discount: 0 })], [{ ...sale, discount: 0 }]);
    expect(plain.sale_discount).toBeUndefined();
  });

  it('the rows add up to the stored total (Subtotal 1440.00, Discount 550.00, CGST 25.67, SGST 25.66, 941.33)', () => {
    const t = invoiceDiscountTotals(inv, { items: LINES.map((l) => ({ qty: l.quantity, rate: l.price, taxRate: l.taxRate })), taxMode: 'EXCLUSIVE' });
    expect(t.rows.map((r) => [r.label, r.amount])).toEqual([['Subtotal', 1440], ['Discount', 550], ['CGST', 25.67], ['SGST', 25.66]]);
    expect(t.taxable).toBe(890);
    expect(t.rateSummary).toEqual([
      // shares of 550: 504.17, 13.37, 32.46 (the last takes the rounding)
      { rate: 5, taxable: 837.46, cgst: 20.94, sgst: 20.93, igst: 0 },
      { rate: 18, taxable: 52.54, cgst: 4.73, sgst: 4.73, igst: 0 },
    ]);
  });

  const layouts = [['classic', null], ['modern', 'modern'], ['compact', 'compact'], ['letterhead', 'letterhead'],
    ['model-classic', 'model-classic'], ['model-modern', 'model-modern'], ['model-bold', 'model-bold'], ['model-compact', 'model-compact']];
  for (const [name, theme] of layouts) {
    it(`${name}: prints Discount 550.00 and the GST after it, never the GST on the full lines`, () => {
      const html = text(renderToStaticMarkup(<InvoiceTemplate previewMode invoice={inv} businessProfile={SHOP} client={CLIENT} onClose={() => {}} themeOverride={theme} />));
      expect(html).toMatch(/Discount\|[−-] ?₹?550\.00/);
      expect(html).toMatch(/CGST\|₹?25\.67/);
      expect(html).toMatch(/SGST\|₹?25\.66/);
      expect(html).toContain('941.33');
      // the undiscounted GST (66.00 + 1.75 + 15.30 = 83.05: 41.53 / 41.52) is not in the totals
      expect(html).not.toMatch(/CGST\|₹?41\.5/);
      // Subtotal - Discount + CGST + SGST = TOTAL
      expect(144000 - 55000 + 2567 + 2566).toBe(figure('941.33'));
    });
  }

  it('the POS receipt of the invoice (Invoices page "POS receipt") prints the same rows', () => {
    const html = text(renderToStaticMarkup(<POSReceipt bare invoice={inv} businessProfile={SHOP} client={CLIENT} onClose={() => {}} />));
    expect(html).toContain('|Subtotal|1440.00|Discount|- 550.00|CGST|25.67|SGST|25.66|');
    expect(html).toContain('941.33');
  });

  it('a bill of the old rule: GST on the full lines, then the discount; still adds up', () => {
    const old = saleOf('EXCLUSIVE', false);
    const html = text(renderToStaticMarkup(<InvoiceTemplate previewMode invoice={withSaleDiscount(autoInvoice(old), old)} businessProfile={SHOP} client={CLIENT} onClose={() => {}} />));
    // 1440.00 + 41.53 + 41.52 - 550.00 = 973.05
    expect(html).toContain('|Subtotal|₹1440.00|CGST|₹41.53|SGST|₹41.52|Discount|- ₹550.00|Grand Total|₹973.05|');
  });

  it('an invoice with a discount of its own, or none from the bill, prints as before', () => {
    expect(invoiceDiscountTotals({ ...inv, discount_total: 10 }, { items: [], taxMode: 'EXCLUSIVE' })).toBeNull();
    expect(invoiceDiscountTotals(autoInvoice(sale), { items: [], taxMode: 'EXCLUSIVE' })).toBeNull();
  });
});

describe('2. CGST + SGST add up to the GST the total holds', () => {
  // 1 x 461.37 at 18% = 83.0466 GST -> 83.05; total 544.42. Halving the
  // unrounded GST printed 41.52 + 41.52 (83.04).
  const sale = { invoice_number: 'S1', id: 'S1', date: '2026-12-10', grand_total: 544.42, paid_amount: 544.42, payment_status: 'PAID', items: [{ name: 'x', quantity: 1, rate: 461.37, taxRate: 18 }] };

  it('POS receipt: Subtotal 461.37 + CGST 41.53 + SGST 41.52 = TOTAL 544.42', () => {
    const html = text(renderToStaticMarkup(<POSReceipt bare invoice={sale} businessProfile={SHOP} client={CLIENT} onClose={() => {}} />));
    expect(html).toContain('|Subtotal|461.37|CGST|41.53|SGST|41.52|');
    expect(html).toContain('₹544.42');
  });

  it('POS receipt, INCLUSIVE: the taxable value is the lines less the rounded GST', () => {
    // 1 x 500 at 18% inside: GST 76.2712 -> 76.27 = 38.14 + 38.13; taxable 423.73
    const inc = { ...sale, grand_total: 500, items: [{ name: 'x', quantity: 1, rate: 500, taxRate: 18 }] };
    const html = text(renderToStaticMarkup(<POSReceipt bare invoice={inc} businessProfile={{ ...SHOP, tax_mode: 'INCLUSIVE' }} client={CLIENT} onClose={() => {}} />));
    expect(html).toContain('|Subtotal|423.73|CGST|38.14|SGST|38.13|');
  });

  it('A4 invoice (classic and a model) derives the halves the same way', () => {
    const inv = { id: 'i1', invoice_number: 'I1', invoice_date: '2026-12-10', grand_total: 544.42, items: sale.items };
    const classic = text(renderToStaticMarkup(<InvoiceTemplate previewMode invoice={inv} businessProfile={SHOP} client={CLIENT} onClose={() => {}} />));
    expect(classic).toContain('|CGST @9%|₹41.53|SGST @9%|₹41.52|');
    const model = text(renderToStaticMarkup(<InvoiceTemplate previewMode invoice={inv} businessProfile={SHOP} client={CLIENT} onClose={() => {}} themeOverride="model-modern" />));
    expect(model).toMatch(/CGST\|41\.53\|SGST\|41\.52/);
  });
});

describe('3. the classic invoice GST label with mixed rates', () => {
  it('mixed rates: a plain CGST / SGST label (not the first line\'s rate); one rate: the rate', () => {
    const mixed = { id: 'i2', invoice_number: 'I2', invoice_date: '2026-12-10', grand_total: 1523.05, items: LINES.map((l) => ({ ...l, rate: l.price })) };
    const html = text(renderToStaticMarkup(<InvoiceTemplate previewMode invoice={mixed} businessProfile={SHOP} client={CLIENT} onClose={() => {}} />));
    // 66.00 + 1.75 + 15.30 = 83.05: 41.53 + 41.52
    expect(html).toContain('|CGST|₹41.53|SGST|₹41.52|');
    expect(html).not.toContain('CGST @2.5%');
    const single = { ...mixed, items: [mixed.items[0]], grand_total: 1386 };
    expect(text(renderToStaticMarkup(<InvoiceTemplate previewMode invoice={single} businessProfile={SHOP} client={CLIENT} onClose={() => {}} />))).toContain('|CGST @2.5%|₹33.00|SGST @2.5%|₹33.00|');
    const inter = { ...mixed, is_interstate: true };
    const ih = text(renderToStaticMarkup(<InvoiceTemplate previewMode invoice={inter} businessProfile={SHOP} client={CLIENT} onClose={() => {}} />));
    expect(ih).toContain('|IGST|₹83.05|');
  });
});

describe('4. a value that rounds to zero prints 0.00, never -0.00', () => {
  it('the shared formatters', () => {
    for (const v of [-0, -1e-12, -0.004, 0]) {
      expect(formatCurrency(v)).toBe('₹0.00');
      expect(formatINR(v)).toBe('₹0.00');
      expect(amt(v)).toBe('0.00');
    }
    // real negatives keep their sign
    expect(formatCurrency(-0.005)).toBe('₹-0.01');
    expect(formatCurrency(-12.5)).toBe('₹-12.50');
    expect(noNegZero(-3)).toBe(-3);
  });

  it('POS bill pane: a fully discounted INCLUSIVE bill shows ₹0.00, not ₹-0.00', () => {
    const cart = [{ uid: 'a', productId: 'a', name: 'Atta', price: 5.11, quantity: 3, taxRate: 5 }, { uid: 'b', productId: 'b', name: 'Soap', price: 58, quantity: 1, taxRate: 12 }];
    const t = computePosTotals(cart, { taxMode: 'INCLUSIVE', discount: '73.33' });
    const rows = totalsRows(t, { taxMode: 'INCLUSIVE' });
    // the float maths leaves a negative zero for the taxable value
    expect(rows.some((r) => Object.is(r.amount, -0) || (r.amount < 0 && r.amount > -0.005))).toBe(true);
    const lineInfo = (item) => ({ key: item.uid, dispQty: item.quantity, dispUnit: 'PCS', dispPrice: item.price, altUnit: null, secondaryUnit: null, canToggleUnit: false, belowCost: false, cost: 0 });
    const html = renderToStaticMarkup(
      <BillPane
        stage="items" cart={cart} lineInfo={lineInfo} selectedUid={null}
        onSelect={() => {}} onStep={() => {}} onQtyCommit={() => {}} onPrice={() => {}} onRemove={() => {}} onToggleUnit={() => {}}
        clientPicker={null} parked={[]} onResume={() => {}} onRemoveHeld={() => {}} onHold={() => {}}
        stores={[]} storeId={null} onStore={() => {}} tableLabel={null} onSendKOT={() => {}} unsentKOTCount={0}
        resto={false} serviceChargePct={0} onServiceCharge={() => {}} splitN={1} onSplit={() => {}}
        rows={rows} total={t.total} note={totalsNote('INCLUSIVE')}
        discount="73.33" onDiscount={() => {}} discountOpen={false} onDiscountOpen={() => {}} discountRef={null}
        showGst belowCostNames={[]} floorWarn={false} isOwner={false}
        onTakePayment={() => {}} canPay
      />,
    );
    expect(html).not.toContain('-0.00');
    expect(html).toContain('₹0.00');
  });

  it('a fully discounted saved bill\'s receipt prints TOTAL ₹0.00', () => {
    const inv = { invoice_number: 'S2', id: 'S2', date: '2026-12-10', grand_total: -0, paid_amount: 0, payment_status: 'PAID', items: [{ name: 'x', quantity: 1, rate: 100, taxRate: 18 }], discount_total: 100, from_sale: true, gst_after_discount: true };
    const html = renderToStaticMarkup(<POSReceipt bare invoice={inv} businessProfile={SHOP} client={CLIENT} onClose={() => {}} />);
    expect(html).not.toContain('-0.00');
    expect(html).toContain('₹0.00');
  });
});
