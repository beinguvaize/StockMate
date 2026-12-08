import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

// The slip printed after a POS sale shows the saved bill's GST, discount,
// client and balance (slipSnapshot), not figures guessed from the total.
vi.mock('../../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1' }) }));

globalThis.React = React;
const { default: CashBillPrint } = await import('./CashBillPrint.jsx');
const { slipSnapshot } = await import('../lib/slipSnapshot');

const text = (html) => html.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');
const render = (sale) => text(renderToStaticMarkup(
  <CashBillPrint sale={sale} business={{ name: 'Shop' }} previewMode onClose={() => {}} />,
));
const line = { name: 'Soap', quantity: 1, price: 100, taxRate: 18 };

describe('POS slip renders', () => {
  it('EXCLUSIVE with a discount: GST and discount rows, walk-in cash bill', () => {
    const t = render(slipSnapshot({
      saleData: { id: 'SAL-1', clientId: 'WALKIN', items: [line], tax: 18, discount: 10, totalAmount: 108, paidAmount: 108, paymentMethod: 'CASH' },
      taxMode: 'EXCLUSIVE',
    }));
    expect(t).toContain('Subtotal ₹100.00');
    expect(t).toContain('GST + ₹18.00');
    expect(t).toContain('Discount - ₹10.00');
    expect(t).toContain('TOTAL ₹108.00');
    expect(t).toContain('Cust: Walk-in');
    expect(t).toContain('Cash Bill');
    expect(t).toContain('This is a cash bill. Not a tax invoice.');
  });

  it('credit sale: client named, balance due, never called a cash bill', () => {
    const t = render(slipSnapshot({
      saleData: { id: 'SAL-2', clientId: 'c1', items: [line], tax: 18, discount: 0, totalAmount: 118, paidAmount: 0, paymentMethod: 'CREDIT', status: 'PENDING' },
      clientName: 'Client A', taxMode: 'EXCLUSIVE',
    }));
    expect(t).toContain('Cust: Client A');
    expect(t).toContain('Pay: CREDIT');
    expect(t).toContain('Credit Bill');
    expect(t).toContain('Balance due ₹118.00');
    expect(t).not.toContain('cash bill');
    expect(t).toContain('Not a tax invoice.');
  });
});
