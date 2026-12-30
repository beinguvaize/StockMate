import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

// The slip printed after a POS sale is the shop's one receipt design, drawn
// from the saved bill's snapshot, with its own title and "Not a tax invoice".
vi.mock('../../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1' }) }));

globalThis.React = React;
const { default: CashBillPrint } = await import('./CashBillPrint.jsx');
const { default: SalePrint } = await import('../../../components/invoice/POSReceipt');
const { slipSnapshot, slipRows } = await import('../lib/slipSnapshot');
const { slipSettings } = await import('../lib/slipSettings');
const { computePosTotals } = await import('../lib/posTotals');
const { saleToInvoice } = await import('../../../lib/saleToInvoice');

const text = (html) => html.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');
const SHOP = { name: 'Shop', gst_no: '29AAAAA0000A1Z5', phone: '0000000000' };
const html = (sale, business = SHOP) => renderToStaticMarkup(
  <CashBillPrint sale={sale} business={business} previewMode onClose={() => {}} />,
);
const render = (sale, business) => text(html(sale, business));
const line = { name: 'Soap', quantity: 1, price: 100, taxRate: 18 };

/** A bill as the counter saves it, from the counter's own totals. */
const rung = (items, { taxMode = 'EXCLUSIVE', deliveryFee = 0, serviceChargePct = 0, discount = '', paid, client = null, method = 'CASH', received } = {}) => {
  const t = computePosTotals(items, { taxMode, deliveryFee, serviceChargePct, discount });
  return slipSnapshot({
    taxMode, clientName: client,
    saleData: {
      id: 'SAL-0a1b2c', clientId: client ? 'c1' : 'WALKIN', items, tax: t.tax, discount: t.discountAmt, gstAfterDiscount: t.gstAfterDiscount,
      fulfillmentType: deliveryFee ? 'DELIVERY' : 'PICKUP', deliveryFee, serviceCharge: t.serviceChargeAmt,
      totalAmount: t.total, paidAmount: paid ?? t.total, paymentMethod: method, amountReceived: received,
    },
  });
};

/** The figures between the items and TOTAL, and the TOTAL. */
const money = (t) => {
  const part = t.slice(t.indexOf('Subtotal'), t.indexOf('Bill amount'));
  const rows = [...part.matchAll(/([A-Za-z][A-Za-z. ]*?) (- )?₹?(-?\d+\.\d\d)/g)].map((m) => [m[1].trim(), Number(m[3]) * (m[2] ? -1 : 1)]);
  const total = rows.pop();
  return { rows, total: total[1], sum: rows.filter(([k]) => !k.startsWith('Incl.')).reduce((a, [, v]) => a + v, 0) };
};

describe('after-sale slip: today\'s words', () => {
  it('a paid bill is a Cash Bill, not a tax invoice, whatever the shop calls its bill', () => {
    for (const bill_settings of [undefined, { bill_title: 'TAX INVOICE' }, { show_footer: false }]) {
      const t = render(rung([line]), { ...SHOP, bill_settings });
      expect(t).toContain(' Cash Bill ');
      expect(t).toContain('This is a cash bill. Not a tax invoice.');
      expect(t).not.toContain('TAX INVOICE');
      expect(t).toContain('Pay: CASH');
    }
  });

  it('carries no terms the slip did not carry before; the reprint has them', () => {
    const shop = { ...SHOP, invoice_terms: 'Goods once sold will not be taken back.' };
    expect(render(rung([line]), shop)).not.toContain('Goods once sold');
    expect(text(renderToStaticMarkup(<SalePrint bare businessProfile={shop} invoice={saleToInvoice({ id: 'SAL-1', items: [line], totalAmount: 118, paidAmount: 118 })} />)))
      .toContain('Goods once sold');
  });

  it('a bill with money owed is a Credit Bill, client named, never called a cash bill', () => {
    const t = render(rung([line], { client: 'Client A', paid: 0, method: 'CREDIT' }));
    expect(t).toContain(' Credit Bill ');
    expect(t).toContain('Bill To: Client A');
    expect(t).toContain('Pay: CREDIT');
    expect(t).toContain('Still due on this bill 118.00');
    expect(t).toContain('Not a tax invoice.');
    expect(t).not.toContain('cash bill');
  });
});

describe('after-sale slip: the customer\'s account', () => {
  it('a named customer\'s slip never prints a balance, zero or not', () => {
    for (const paid of [0, 50, 118]) {
      const t = render(rung([line], { client: 'Client A', paid }));
      expect(t).not.toContain('YOU OWE NOW');
      expect(t).not.toContain('ADVANCE WITH US');
      expect(t).not.toContain('Older bills');
    }
  });

  it('extra cash from a named customer is not called change; a walk-in\'s is', () => {
    expect(render(rung([line], { client: 'Client A', received: 200 }))).toContain('Paid over this bill 82.00');
    expect(render(rung([line], { received: 200 }))).toContain('Change returned 82.00');
  });

  it('a reprint still prints the balance', () => {
    const t = text(renderToStaticMarkup(<SalePrint bare businessProfile={SHOP} client={{ id: 'c1', name: 'Client A', outstanding_balance: 300 }}
      invoice={saleToInvoice({ id: 'SAL-1', shopId: 'c1', items: [line], totalAmount: 118, paidAmount: 0 })} />));
    expect(t).toContain('YOU OWE NOW 300.00');
    expect(t).toContain('TAX INVOICE');
  });
});

describe('after-sale slip: the money', () => {
  const goods = [line, { name: 'Rice', quantity: 0.25, price: 333.33, taxRate: 5 }];
  for (const taxMode of ['EXCLUSIVE', 'INCLUSIVE', 'NONE']) {
    for (const discount of ['', '17.35']) {
      for (const extra of [{}, { deliveryFee: 40 }, { serviceChargePct: 10 }, { deliveryFee: 40, serviceChargePct: 10 }]) {
        it(`${taxMode}, discount ${discount || 0}, ${JSON.stringify(extra)}: rows add up to the saved total`, () => {
          const sale = rung(goods, { taxMode, discount, ...extra });
          for (const bill_settings of [{}, { show_tax_breakdown: false }, { show_discount: false }]) {
            const m = money(render(sale, { ...SHOP, bill_settings }));
            expect(m.total).toBe(sale.totalAmount);
            expect(m.sum).toBeCloseTo(sale.totalAmount, 2);
          }
          const { rows } = money(render(sale));
          const names = rows.map(([k]) => k);
          expect(names.includes('Delivery')).toBe(!!extra.deliveryFee);
          expect(names.includes('Service charge')).toBe(!!extra.serviceChargePct);
          // The GST printed is the GST that was saved.
          const gst = rows.filter(([k]) => /[CS]GST$/.test(k)).reduce((a, [, v]) => a + v, 0);
          expect(gst).toBeCloseTo(slipRows(sale).find((r) => r.key === 'gst')?.amount ?? 0, 2);
        });
      }
    }
  }

  it('a packet line prints packets, at the packet price', () => {
    const pack = { name: 'Masala', quantity: 0.5, price: 120, taxRate: 0, sellUnitName: 'PACK', sellQty: 2, sellUnitPrice: 30 };
    const t = render(rung([pack], { taxMode: 'NONE' }));
    expect(t).toContain('Masala · 2 PACK 2 30.00 60.00');
    expect(t).toContain('Items / Qty 1 / 2');
    // The reprint of the saved sale shows the same.
    const again = text(renderToStaticMarkup(<SalePrint bare businessProfile={{ ...SHOP, tax_mode: 'NONE' }}
      invoice={saleToInvoice({ id: 'SAL-1', items: [pack], totalAmount: 60, paidAmount: 60 })} />));
    expect(again).toContain('Masala · 2 PACK 2 30.00 60.00');
  });

  it('packet figures that do not come to the line\'s money are not printed', () => {
    const odd = { name: 'Masala', quantity: 0.5, price: 120, taxRate: 0, sellUnitName: 'PACK', sellQty: 3, sellUnitPrice: 30 };
    const t = text(renderToStaticMarkup(<SalePrint bare businessProfile={{ ...SHOP, tax_mode: 'NONE' }}
      invoice={saleToInvoice({ id: 'SAL-1', items: [odd], totalAmount: 60, paidAmount: 60 })} />));
    expect(t).toContain('Masala 0.5 120.00 60.00');
  });

  it('a reprint with no discount names the delivery fee in its total', () => {
    const again = (sale) => text(renderToStaticMarkup(<SalePrint bare businessProfile={SHOP} invoice={saleToInvoice({ id: 'SAL-1', items: [line], paidAmount: 0, ...sale })} />));
    expect(again({ totalAmount: 158, delivery_method: 'DELIVERY' })).toContain('Delivery fee 40.00');
    expect(again({ totalAmount: 128 })).toContain('Other charges 10.00');
    expect(again({ totalAmount: 118 })).not.toMatch(/Delivery fee|Other charges|Round Off/);
    // An old bill saved below its lines prints as it always has.
    expect(again({ totalAmount: 100 })).not.toMatch(/Other charges/);
  });

  it('adds fractions without float noise', () => {
    expect(render(rung([0.1, 0.2].map((quantity) => ({ ...line, quantity }))))).toContain('Items / Qty 2 / 0.3');
  });
});

describe('after-sale slip: the shop\'s settings', () => {
  it('follows the receipt switches', () => {
    expect(render(rung([line]))).toContain('GSTIN: 29AAAAA0000A1Z5');
    expect(render(rung([line]), { ...SHOP, bill_settings: { show_gstin: false } })).not.toContain('29AAAAA');
    expect(render(rung([line]), { ...SHOP, bill_settings: { footer_message: 'Come again' } })).toContain('Come again');
  });

  it('the barcode follows its switch', () => {
    expect(html(rung([line]))).toContain('<svg');
    expect(html(rung([line]), { ...SHOP, bill_settings: { show_barcode: false } })).not.toContain('<svg');
  });

  it('no counter\'s paper changes', () => {
    const width = (business) => /width:(\d+)px/.exec(html(rung([line]), { ...SHOP, ...business }))[1];
    expect(width({})).toBe('302');
    expect(width({ print_settings: { paper: '58' } })).toBe('219');
    expect(width({ print_settings: { paper: 'A4' }, bill_settings: {} })).toBe('302');
    // Settings writes both at once: this slip's own width stays the one used.
    expect(width({ print_settings: { paper: '58' }, bill_settings: { paper_width: '80' } })).toBe('219');
    expect(width({ print_settings: { paper: '80' }, bill_settings: { paper_width: '58' } })).toBe('302');
    // None saved for this slip: the receipt's.
    expect(width({ bill_settings: { paper_width: '58' } })).toBe('219');
  });

  it('a saved text that is not text never stops a slip', () => {
    const odd = { ...SHOP, bill_settings: { bill_title: { a: 1 }, footer_message: ['x', {}] }, print_settings: { docTexts: { rcptFooter: { a: 1 } } } };
    expect(html(rung([line]), odd)).toBe(html(rung([line])));
  });

  it('a footer typed for the old slip prints until the receipt has its own', () => {
    const print_settings = { docTexts: { rcptFooter: 'Visit our new shop' } };
    expect(slipSettings({ print_settings }).footer_message).toBe('Visit our new shop');
    expect(slipSettings({ print_settings, bill_settings: { footer_message: 'Come again' } }).footer_message).toBe('Come again');
    expect(slipSettings({ print_settings: { docTexts: { rcptFooter: 'Thank you! Visit again.' } } }).footer_message).toBeUndefined();
  });
});
