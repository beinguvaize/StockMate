import { describe, it, expect } from 'vitest';
import {
  waitingInvoiceRow, isWaitingInvoice, invoiceIdForSale, saleItemsForInvoice, WAITING_NUMBER,
} from './waitingInvoice';

/**
 * The invoice of a bill still waiting on this device: the row the server will
 * write (process_sale, 20270176), with no number.
 */

const client = { id: 'C1', name: 'A client' };
const base = { saleId: 'SAL-1', tenantId: 'T1', client, items: [], totalAmount: 1180, date: '2026-12-12', now: '2026-12-12T10:00:00Z' };

describe('waitingInvoiceRow', () => {
  it('has the id process_sale gives the bill\'s invoice, and NO number', () => {
    const row = waitingInvoiceRow({ ...base, paidAmount: 0 });
    expect(row.id).toBe('INV-SAL-1');
    expect(row.id).toBe(invoiceIdForSale('SAL-1'));
    expect(row.sale_id).toBe('SAL-1');
    expect(row.invoice_number).toBeNull();
    expect(row.client_id).toBe('C1');
    expect(row.client_name).toBe('A client');
    expect(row.invoice_date).toBe('2026-12-12');
  });

  it('follows the server\'s paid rule: paid in full, part paid, unpaid', () => {
    expect(waitingInvoiceRow({ ...base, paidAmount: 1180 })).toMatchObject({ payment_status: 'PAID', paid_amount: 1180, delivery_status: null });
    expect(waitingInvoiceRow({ ...base, paidAmount: 5000 })).toMatchObject({ payment_status: 'PAID', paid_amount: 1180 });
    expect(waitingInvoiceRow({ ...base, paidAmount: 180 })).toMatchObject({ payment_status: 'PARTIAL', paid_amount: 180, delivery_status: 'PENDING' });
    expect(waitingInvoiceRow({ ...base, paidAmount: 0 })).toMatchObject({ payment_status: 'UNPAID', paid_amount: 0, delivery_status: 'PENDING' });
    expect(waitingInvoiceRow({ ...base, totalAmount: 10.005, paidAmount: 0 }).grand_total).toBe(10.01);
  });

  it('is none for a walk-in bill (the server writes no invoice for it)', () => {
    expect(waitingInvoiceRow({ ...base, client: null, paidAmount: 0 })).toBeNull();
    expect(waitingInvoiceRow({ ...base, client: { name: 'typed, not a client' }, paidAmount: 0 })).toBeNull();
    expect(waitingInvoiceRow({ ...base, saleId: null, paidAmount: 0 })).toBeNull();
  });
});

describe('isWaitingInvoice', () => {
  it('is true only for a bill\'s invoice with no number', () => {
    expect(isWaitingInvoice(waitingInvoiceRow({ ...base, paidAmount: 0 }))).toBe(true);
    // The server's row (merged over it after the sync) has a number.
    expect(isWaitingInvoice({ ...waitingInvoiceRow({ ...base, paidAmount: 0 }), invoice_number: 'INV-0042' })).toBe(false);
    // Any other invoice with no number is not "waiting".
    expect(isWaitingInvoice({ id: 'INV-X', sale_id: null, invoice_number: null })).toBe(false);
    expect(isWaitingInvoice({ id: 'OTHER', sale_id: 'SAL-1', invoice_number: null })).toBe(false);
    expect(isWaitingInvoice(null)).toBe(false);
    expect(WAITING_NUMBER).toBe('Number on sync');
  });
});

describe('saleItemsForInvoice', () => {
  it('maps the screen\'s lines as placeSale sends them to process_sale', () => {
    expect(saleItemsForInvoice([{ productId: 'P1', name: 'Rice', quantity: 2, price: 50, taxRate: 5, cess_rate: 0, hsn_code: '1006' }]))
      .toEqual([{ id: 'P1', quantity: 2, name: 'Rice', rate: 50, taxRate: 5, cess: 0, hsn: '1006' }]);
  });
});
