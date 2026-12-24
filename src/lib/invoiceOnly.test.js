import { describe, it, expect } from 'vitest';
import {
  isLegacyManualType, invoiceOnlyNumber, invoiceOnlyPartyMissing, isInvoiceOnlyEstimate,
  invoiceOnlyRow, invoiceOnlyPrintBill, invoiceOnlySaveResult, invoiceOnlyDoc,
} from './invoiceOnly';
import { summarizeInvoices, filterInvoices, resolveInvoiceStatus, invoiceOutstanding, invoiceCsvRows, STATUS_LABEL } from './invoiceList';

const NOW = new Date(2026, 11, 12, 10, 0, 0);
const est = (o = {}) => ({
  id: 'EST-1', doc_type: 'MANUAL_INVOICE', status: 'ACCEPTED', estimate_number: 'MB-ABC',
  estimate_date: '2026-12-10', client_id: 'c1', client_name: 'Client A', client_gstin: '32ABCDE1234F1Z5',
  grand_total: 3115, taxable_amount: 2920, items: [{ name: 'Rice' }], ...o,
});
const inv = (o) => ({ id: o.invoice_number, grand_total: 1000, paid_amount: 0, payment_status: 'UNPAID', invoice_date: '2026-12-11', ...o });

describe('old Manual bill links', () => {
  it('MANUAL_INVOICE (the real key) and MANUAL_BILL both mean Invoice only', () => {
    expect(isLegacyManualType('MANUAL_INVOICE')).toBe(true);
    expect(isLegacyManualType('MANUAL_BILL')).toBe(true);
    expect(isLegacyManualType('SALES_INVOICE')).toBe(false);
    expect(isLegacyManualType(null)).toBe(false);
  });
  it('numbers stay MB- plus a device code', () => {
    expect(invoiceOnlyNumber(1765512000000)).toMatch(/^MB-[0-9A-Z]+$/);
  });
});

describe('customer is required', () => {
  it('blank or Walk-in is missing; a named customer is not', () => {
    expect(invoiceOnlyPartyMissing(null)).toBe(true);
    expect(invoiceOnlyPartyMissing({ name: '  ' })).toBe(true);
    expect(invoiceOnlyPartyMissing({ name: 'Walk-in' })).toBe(true);
    expect(invoiceOnlyPartyMissing({ name: 'walk in customer' })).toBe(true);
    expect(invoiceOnlyPartyMissing({ name: 'Client A' })).toBe(false);
  });
});

describe('which saved rows list on Invoices', () => {
  it('manual bills only, not rejected, converted or deleted', () => {
    expect(isInvoiceOnlyEstimate(est())).toBe(true);
    expect(isInvoiceOnlyEstimate(est({ status: 'DRAFT' }))).toBe(true);
    expect(isInvoiceOnlyEstimate(est({ doc_type: 'QUOTATION' }))).toBe(false);
    expect(isInvoiceOnlyEstimate(est({ status: 'REJECTED' }))).toBe(false);
    expect(isInvoiceOnlyEstimate(est({ status: 'CONVERTED' }))).toBe(false);
    expect(isInvoiceOnlyEstimate(est({ deleted_at: '2026-12-11T00:00:00Z' }))).toBe(false);
  });
  it('maps to an invoice-shaped row that keeps no payment and its old number', () => {
    const r = invoiceOnlyRow(est());
    expect(r).toMatchObject({ invoice_only: true, invoice_number: 'MB-ABC', invoice_date: '2026-12-10', grand_total: 3115, paid_amount: 0, payment_status: null });
    expect(r.id).toBe('invoice-only:EST-1');
    expect(resolveInvoiceStatus(r, NOW)).toBe('INVOICE_ONLY');
    expect(STATUS_LABEL.INVOICE_ONLY).toBe('No payment kept');
    expect(invoiceOutstanding(r)).toBe(0);
  });
  it('prints as Manual bill did: no id (no view link), no pay-by-UPI box', () => {
    const b = invoiceOnlyPrintBill(invoiceOnlyRow(est()));
    expect(b).not.toHaveProperty('id');
    expect(b.payment_status).toBe('PAID');
    expect(b.invoice_number).toBe('MB-ABC');
  });
});

describe('Invoices figures leave Invoice only out', () => {
  const rows = [
    inv({ invoice_number: 'INV-1', payment_status: 'PAID', paid_amount: 1000 }),
    inv({ invoice_number: 'INV-2', grand_total: 500 }),
    invoiceOnlyRow(est()),
  ];
  it('not in Total billed, Collected, Outstanding or Overdue; counted on its own', () => {
    const s = summarizeInvoices(rows, () => true, NOW);
    expect(s.revenue).toBe(1500);
    expect(s.paidAmt).toBe(1000);
    expect(s.unpaidAmt).toBe(500);
    expect(s.unpaidCt).toBe(1);
    expect(s.count).toBe(2);
    expect(s.onlyAmt).toBe(3115);
    expect(s.onlyCt).toBe(1);
    expect(s.allCt).toBe(3);
  });
  it('has its own filter tab and is not under Paid or Pending', () => {
    expect(filterInvoices(rows, { status: 'INVOICE_ONLY', now: NOW }).map((r) => r.invoice_number)).toEqual(['MB-ABC']);
    expect(filterInvoices(rows, { status: 'PAID', now: NOW }).map((r) => r.invoice_number)).toEqual(['INV-1']);
    expect(filterInvoices(rows, { status: 'UNPAID', now: NOW }).map((r) => r.invoice_number)).toEqual(['INV-2']);
    expect(filterInvoices(rows, { query: 'mb-abc', now: NOW })).toHaveLength(1);
  });
  it('exports with nothing outstanding', () => {
    const [r] = invoiceCsvRows([invoiceOnlyRow(est())], (i) => i.client_name, NOW);
    expect(r).toMatchObject({ invoice: 'MB-ABC', outstanding: 0, paid_amount: 0, status: 'INVOICE_ONLY' });
  });
});

describe('server running number (create_invoice_only)', () => {
  it('a new save takes the server\'s number', () => {
    expect(invoiceOnlySaveResult('EST-1', { id: 'EST-1', estimate_number: 'MB-0042', created: true }, null))
      .toEqual({ error: null, id: 'EST-1', number: 'MB-0042', created: true });
  });
  it('a resend answers with the number already given, not a new one', () => {
    const r = invoiceOnlySaveResult('EST-1', { id: 'EST-1', estimate_number: 'MB-0042', created: false }, null);
    expect(r).toMatchObject({ error: null, number: 'MB-0042', created: false });
  });
  it('keeps the real error; an answer with no number is an error, never a blank invoice', () => {
    const e = new Error('Failed to fetch');
    expect(invoiceOnlySaveResult('EST-1', null, e)).toEqual({ error: e, id: 'EST-1' });
    expect(invoiceOnlySaveResult('EST-1', {}, null).error.message).toMatch(/no number/);
    expect(invoiceOnlySaveResult('EST-1', null, null).error).toBeTruthy();
  });
  it('sends the screen\'s document with its item names; number, type and status are the server\'s', () => {
    const gst = { items: [{ name: 'Rice', productId: 'p1', qty: 1, rate: 10 }], taxable: 10, totalTax: 0, cgst: 0, sgst: 0, igst: 0, roundOff: 0, totalDiscount: 1 };
    const d = invoiceOnlyDoc({ party: { id: 'c1', name: 'Client A', state: 'Kerala' }, date: '2026-12-12', businessState: 'Kerala', interstate: false, gst, billDiscount: '2', finalTotal: 8, notes: '' });
    expect(d).toMatchObject({ client_id: 'c1', client_name: 'Client A', estimate_date: '2026-12-12', place_of_supply: 'Kerala', discount_total: 3, grand_total: 8, notes: null });
    expect(d.items[0].name).toBe('Rice');
    expect(d).not.toHaveProperty('estimate_number');
    expect(d).not.toHaveProperty('doc_type');
    expect(d).not.toHaveProperty('status');
  });
});
