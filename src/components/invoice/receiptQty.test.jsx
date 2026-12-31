import React from 'react';
import { describe, it, expect } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import POSReceipt from './POSReceipt';
import { saleToInvoice } from '../../lib/saleToInvoice';

/**
 * The quantity on the thermal receipt. It was rounded to a whole number:
 * 0.25 printed "0" and 1.5 printed "2", beside the right amount. A saved POS
 * line carries no unit, so the print cannot depend on one. Made-up data.
 */
globalThis.React = React;

const CASES = [
  [0.25, 'KG', '0.25'],
  [1.5, 'KG', '1.5'],
  [0.2, 'LITRE', '0.2'],
  [3, 'PCS', '3'],
  [2, undefined, '2'],
  [0.5, undefined, '0.5'],
  [0.75, 'Kg', '0.75'],
  [0.125, 'kg', '0.125'],
  [0.5, 'PCS', '0.5'],
  [0.1 + 0.2, undefined, '0.3'],
];

const printedQty = (invoice) => renderToStaticMarkup(
  <POSReceipt bare invoice={invoice} businessProfile={{ name: 'Demo' }} onClose={() => {}} />,
).match(/<span class="w-8 text-right">([^<]*)<\/span>/)[1];

describe('POS receipt quantity', () => {
  it.each(CASES)('an invoice line of %s %s prints %s', (qty, unit, printed) => {
    expect(printedQty({ id: 'INV-1', grand_total: 10, items: [{ name: 'Item', qty, unit, rate: 10 }] })).toBe(printed);
  });

  it.each(CASES)('a saved sale line of %s %s prints %s', (quantity, unit, printed) => {
    expect(printedQty(saleToInvoice({ id: 'SAL-1', totalAmount: 10, items: [{ name: 'Item', quantity, unit, price: 10 }] }))).toBe(printed);
  });
});
