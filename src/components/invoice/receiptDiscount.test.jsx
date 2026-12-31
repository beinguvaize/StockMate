import React from 'react';
import { describe, it, expect } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import POSReceipt from './POSReceipt';
import { receiptDiscountRows } from './receiptTotals';
import { saleToInvoice } from '../../lib/saleToInvoice';
import { computePosTotals } from '../../pages/sales/lib/posTotals';
import { LEGACY_CLIENT, LEGACY_SHOPS } from './legacyPrint.cases';

/**
 * A saved sale's receipt (sales list Print, the phone's /embed/receipt) on a
 * bill with a bill discount. It printed no Discount row and GST on the full
 * lines under the stored total, so the rows did not add up to TOTAL:
 * Subtotal 1440.00, CGST 41.52, SGST 41.52, TOTAL 941.33 (demo bill).
 * Made-up data.
 */
globalThis.React = React;

const LINES = [
  { name: 'Item one', quantity: 1, price: 1320, taxRate: 5 },
  { name: 'Item two', quantity: 1, price: 35, taxRate: 5 },
  { name: 'Item three', quantity: 1, price: 85, taxRate: 18 },
];
const r2 = (n) => Math.round(n * 100) / 100;

/** A saved sales row, its total worked out the way the POS saves it. */
function savedSale(taxMode, { discount = 550, flagged = true, ...extra } = {}) {
  const t = computePosTotals(LINES, { taxMode, discount: String(discount) });
  // An old-rule bill (before 20270170): GST on the full lines, discount after it.
  const total = flagged ? t.total : (taxMode === 'EXCLUSIVE'
    ? t.subtotal + LINES.reduce((a, l) => a + l.price * l.quantity * l.taxRate / 100, 0) - discount
    : t.subtotal - discount);
  return {
    id: 'SAL-D1', date: '2026-12-10', created_at: '2026-12-10T05:00:00Z', status: 'COMPLETED',
    items: LINES, discount, gst_after_discount: flagged && taxMode !== 'NONE',
    totalAmount: r2(total), paidAmount: r2(total), delivery_method: 'PICKUP', ...extra,
  };
}

const SHOP = {
  EXCLUSIVE: LEGACY_SHOPS.registered,
  INCLUSIVE: { ...LEGACY_SHOPS.registered, tax_mode: 'INCLUSIVE' },
  NONE: LEGACY_SHOPS.taxModeNone,
};

/** The rows printed from Subtotal to TOTAL, as [label, text]. */
function printedRows(html) {
  const out = [];
  const re = /<div class="flex justify-between(?: text-\[13px\] font-black)?"><span>([^<]*)<\/span><span>([^<]*)<\/span><\/div>/g;
  let m;
  while ((m = re.exec(html))) out.push([m[1], m[2].replace('₹', '')]);
  const from = out.findIndex(([l]) => l === 'Subtotal');
  const to = out.findIndex(([l]) => l === 'TOTAL');
  return out.slice(from, to + 1);
}

/** Subtotal, then each row added or taken off (Incl. rows are shown, not added): equals TOTAL to the paisa. */
function addsUp(rows) {
  const paise = (t) => Math.round(parseFloat(t.replace(/^- /, '')) * 100);
  let sum = 0;
  for (const [label, text] of rows.slice(0, -1)) {
    if (label.startsWith('Incl.')) continue;
    sum += text.startsWith('- ') ? -paise(text) : paise(text);
  }
  return sum === paise(rows[rows.length - 1][1]);
}

const render = (sale, biz) => renderToStaticMarkup(
  <POSReceipt bare invoice={saleToInvoice(sale)} businessProfile={biz} client={LEGACY_CLIENT} onClose={() => {}} />,
);

describe('a discounted bill on the saved-sale receipt', () => {
  it('EXCLUSIVE, GST after the discount (the demo bill): Discount first, GST on what is left', () => {
    const sale = savedSale('EXCLUSIVE');
    expect(sale.totalAmount).toBe(941.33);
    const rows = printedRows(render(sale, SHOP.EXCLUSIVE));
    expect(rows).toEqual([
      ['Subtotal', '1440.00'],
      ['Discount', '- 550.00'],
      ['CGST', '25.67'],
      ['SGST', '25.66'],
      ['TOTAL', '941.33'],
    ]);
    // 1440.00 - 550.00 + 25.67 + 25.66 = 941.33
    expect(addsUp(rows)).toBe(true);
  });

  it('EXCLUSIVE, saved before GST-after-discount: GST on the full lines as before, Discount after it', () => {
    const sale = savedSale('EXCLUSIVE', { flagged: false });
    const rows = printedRows(render(sale, SHOP.EXCLUSIVE));
    expect(rows).toEqual([
      ['Subtotal', '1440.00'],
      ['CGST', '41.53'],
      ['SGST', '41.52'],
      ['Discount', '- 550.00'],
      ['TOTAL', '973.05'],
    ]);
    expect(addsUp(rows)).toBe(true);
  });

  it('INCLUSIVE, GST after the discount: GST is inside what is left, shown and not added', () => {
    const sale = savedSale('INCLUSIVE');
    expect(sale.totalAmount).toBe(890);
    const rows = printedRows(render(sale, SHOP.INCLUSIVE));
    expect(rows).toEqual([
      ['Subtotal', '1440.00'],
      ['Discount', '- 550.00'],
      ['Incl. CGST', '23.95'],
      ['Incl. SGST', '23.94'],
      ['TOTAL', '890.00'],
    ]);
    expect(addsUp(rows)).toBe(true);
  });

  it('INCLUSIVE, saved before GST-after-discount: taxable, CGST, SGST as before, then Discount', () => {
    const sale = savedSale('INCLUSIVE', { flagged: false });
    const rows = printedRows(render(sale, SHOP.INCLUSIVE));
    expect(rows.map(([l]) => l)).toEqual(['Subtotal', 'CGST', 'SGST', 'Discount', 'TOTAL']);
    expect(rows[3]).toEqual(['Discount', '- 550.00']);
    expect(rows[4]).toEqual(['TOTAL', '890.00']);
    expect(addsUp(rows)).toBe(true);
  });

  it('NONE: Subtotal, Discount, TOTAL', () => {
    const rows = printedRows(render(savedSale('NONE'), SHOP.NONE));
    expect(rows).toEqual([['Subtotal', '1440.00'], ['Discount', '- 550.00'], ['TOTAL', '890.00']]);
    expect(addsUp(rows)).toBe(true);
  });

  it('adds up in every mode and rule, with the Discount row or the GST rows switched off', () => {
    for (const mode of ['EXCLUSIVE', 'INCLUSIVE', 'NONE']) {
      for (const flagged of [true, false]) {
        for (const bill_settings of [{}, { show_discount: false }, { show_tax_breakdown: false }]) {
          for (const discount of [550, 0.37, 1439.99]) {
            const rows = printedRows(render(savedSale(mode, { flagged, discount }), { ...SHOP[mode], bill_settings }));
            expect(addsUp(rows), `${mode} ${flagged} ${JSON.stringify(bill_settings)} ${discount}: ${JSON.stringify(rows)}`).toBe(true);
            if (bill_settings.show_discount === false) expect(rows.some(([l]) => l === 'Discount')).toBe(false);
            else expect(rows.some(([l]) => l === 'Discount')).toBe(true);
          }
        }
      }
    }
  });

  it('a delivery fee in the stored total prints as its own row, not hidden', () => {
    const sale = savedSale('EXCLUSIVE', { delivery_method: 'DELIVERY' });
    sale.totalAmount = r2(sale.totalAmount + 40);
    const rows = printedRows(render(sale, SHOP.EXCLUSIVE));
    expect(rows).toContainEqual(['Delivery fee', '40.00']);
    expect(addsUp(rows)).toBe(true);
  });
});

describe('a bill with no discount prints as it did', () => {
  it('saleToInvoice output with no discount renders the same as without the new fields', () => {
    for (const mode of ['EXCLUSIVE', 'INCLUSIVE', 'NONE']) {
      const sale = savedSale(mode, { discount: 0 });
      const inv = saleToInvoice(sale);
      const { discount_total: _d, gst_after_discount: _g, is_delivery: _i, from_sale: _f, ...old } = inv;
      expect(renderToStaticMarkup(<POSReceipt bare invoice={inv} businessProfile={SHOP[mode]} client={LEGACY_CLIENT} onClose={() => {}} />))
        .toBe(renderToStaticMarkup(<POSReceipt bare invoice={old} businessProfile={SHOP[mode]} client={LEGACY_CLIENT} onClose={() => {}} />));
    }
  });
});

describe('receiptDiscountRows', () => {
  it('follows the server split: the last line takes the rounding', () => {
    const items = LINES.map((l) => ({ qty: l.quantity, rate: l.price, taxRate: l.taxRate }));
    const r = receiptDiscountRows({ items, taxMode: 'EXCLUSIVE', discount: 550, gstAfterDiscount: true, grandTotal: 941.33 });
    // shares 504.17 + 13.37 + 32.46 = 550; GST 40.7915 + 1.0815 + 9.4572 = 51.33
    expect(r).toMatchObject({ discount: 550, gst: 51.33, cgst: 25.67, sgst: 25.66 });
    expect(r.rows.map((x) => x.key)).toEqual(['subtotal', 'discount', 'cgst', 'sgst']);
  });

  it('a total the rows cannot account for by a paisa prints a Round Off row', () => {
    const r = receiptDiscountRows({ items: [{ qty: 1, rate: 100, taxRate: 0 }], taxMode: 'NONE', discount: 10, grandTotal: 90.01 });
    expect(r.rows[r.rows.length - 1]).toEqual({ key: 'other', label: 'Round Off', amount: 0.01, sign: '+' });
  });
});
