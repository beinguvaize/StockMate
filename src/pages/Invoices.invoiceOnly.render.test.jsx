import React from 'react';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter } from 'react-router-dom';

/**
 * The Invoices list with an "Invoice only" bill (old Manual bill) beside real
 * invoices: tagged, "No payment kept", and out of the money tiles.
 */
const state = {};
vi.mock('../lib/supabase', () => ({ supabase: { from: () => ({}), rpc: async () => ({}) } }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: { name: 'Test Shop' }, currentTenant: { plan: 'PRO' } }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {} }) }));
vi.mock('../hooks/usePeople', () => ({ usePeople: () => ({ clients: [] }) }));
vi.mock('../hooks/useSales', () => ({ useSales: () => ({ invoices: state.invoices, recordInvoicePayment() {}, enqueueIrn() {}, refetch() {} }) }));
vi.mock('../hooks/useEstimates', () => ({ useEstimates: () => ({ estimates: state.estimates }) }));

globalThis.React = React;
const { default: Invoices } = await import('./Invoices.jsx');
const render = () => renderToStaticMarkup(<MemoryRouter initialEntries={['/invoices']}><Invoices /></MemoryRouter>);
const text = (h) => h.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');

describe('Invoices page: Invoice only rows', () => {
  beforeEach(() => {
    state.invoices = [
      { id: 'i1', invoice_number: 'INV-0410', client_name: 'Client B', grand_total: 4120, paid_amount: 4120, payment_status: 'PAID', invoice_date: '2026-12-10' },
      { id: 'i2', invoice_number: 'INV-0411', client_name: 'Client C', grand_total: 1389, paid_amount: 500, payment_status: 'PARTIAL', invoice_date: '2026-12-11' },
    ];
    state.estimates = [
      { id: 'e1', doc_type: 'MANUAL_INVOICE', status: 'ACCEPTED', estimate_number: 'MB-X19', client_name: 'Client A', grand_total: 3115, estimate_date: '2026-12-12' },
      { id: 'e2', doc_type: 'QUOTATION', status: 'SENT', estimate_number: 'EST-1', client_name: 'Client D', grand_total: 999, estimate_date: '2026-12-12' },
      { id: 'e3', doc_type: 'MANUAL_INVOICE', status: 'REJECTED', estimate_number: 'MB-REJ', client_name: 'Client E', grand_total: 50, estimate_date: '2026-12-12' },
    ];
  });

  it('lists the bill tagged, with No payment kept, and leaves it out of the money tiles', () => {
    const t = text(render());
    expect(t).toContain('MB-X19');
    expect(t).toContain('Invoice only');
    expect(t).toContain('No payment kept');
    expect(t).not.toContain('EST-1');
    expect(t).not.toContain('MB-REJ');
    // Total billed and Collected are the two real invoices only.
    expect(t).toContain('Total billed ₹5,509.00 2 invoices');
    expect(t).toContain('Collected ₹4,120.00');
    expect(t).toContain('Outstanding ₹889.00');
    // Its own tile and tab.
    expect(t).toContain('Invoice only ₹3,115.00 1 invoice · not in the figures');
    expect(t).toMatch(/All\s*3/);
  });
});
