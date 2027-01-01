import React from 'react';
import { describe, it, expect } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import POSReceipt from './POSReceipt';
import { saleToInvoice } from '../../lib/saleToInvoice';

/** The receipt of a cancelled bill asks for no money. Made-up data. */
globalThis.React = React;

const SHOP = { name: 'Sample Traders', upi_id: 'sample@upi', invoice_terms: 'Payment due within 15 days. Goods once sold are not returned.' };
const print = (invoice) => renderToStaticMarkup(
  <POSReceipt bare invoice={invoice} businessProfile={SHOP} client={{ id: 'C1', name: 'Test Buyer', outstanding_balance: 300 }} />);
const sale = (o) => saleToInvoice({
  id: 'SAL-1', shopId: 'C1', date: '2026-12-20', status: 'PENDING', paymentStatus: 'UNPAID',
  items: [{ name: 'Rice', quantity: 1, price: 500 }], totalAmount: 500, paidAmount: 0, ...o,
});
const invoice = (o) => ({
  id: 'INV-1', client_id: 'C1', invoice_number: 'N1', invoice_date: '2026-12-20', due_date: '2026-12-30',
  items: [{ name: 'Rice', quantity: 1, rate: 500 }], grand_total: 500, paid_amount: 0, payment_status: 'UNPAID', status: 'ISSUED', ...o,
});
const AT = '2026-12-20T10:00:00Z';

describe('the receipt of a cancelled bill', () => {
  it.each([
    ['sale, voided_at, unpaid', sale({ voided_at: AT })],
    ['sale, voided_at, part paid', sale({ voided_at: AT, paymentStatus: 'PARTIAL', paidAmount: 200 })],
    ['sale, voided_at, completed', sale({ voided_at: AT, status: 'COMPLETED', paymentStatus: 'PAID', paidAmount: 500 })],
    ['sale, status alone', sale({ status: 'VOIDED' })],
    ['sale, payment status alone, completed', sale({ status: 'COMPLETED', paymentStatus: 'VOIDED' })],
    ['invoice, cancelled, unpaid', invoice({ status: 'CANCELLED' })],
    ['invoice, cancelled, part paid', invoice({ status: 'CANCELLED', payment_status: 'PARTIAL', paid_amount: 200 })],
    ['invoice, cancelled, paid', invoice({ status: 'CANCELLED', payment_status: 'PAID', paid_amount: 500 })],
  ])('%s: marked, nothing due, no QR', (_, inv) => {
    const html = print(inv);
    expect(html).toContain('*** VOIDED ***');
    expect(html).not.toMatch(/PAYMENT DUE|\*\*\* PAID|still due|Balance Due|OWE NOW|Scan to pay|payment due/i);
    expect(html).toContain('TOTAL');
    expect(html).not.toContain('sample@upi');
  });
  it('a live bill prints as before', () => {
    for (const inv of [sale({}), invoice({})]) {
      const html = print(inv);
      for (const w of ['*** PAYMENT DUE ***', 'Still due on this bill', 'Scan to pay', 'Payment due within 15 days']) expect(html).toContain(w);
    }
    const paid = print(sale({ status: 'COMPLETED', paidAmount: 500 }));
    for (const w of ['*** PAID ***', 'sample@upi']) expect(paid).toContain(w);
  });
});
