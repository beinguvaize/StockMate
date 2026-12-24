import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * "Invoice only" on the New invoice screen (approved drawing, Dec 2026).
 *
 * Mounted with every data hook stubbed. The save hooks are spies: switch on
 * must save through createInvoiceOnly (the server's create_invoice_only,
 * which numbers it MB-0001...) and never call placeSale; switch off is
 * today's sale.
 * miniDom fires no events, so a click calls the element's React onClick.
 */

const state = {};
vi.mock('../../lib/supabase', () => ({ supabase: {
  from: (t) => ({ select: () => ({ eq: (_c, v) => ({ maybeSingle: async () => state.lookup(t, v) }) }) }),
  rpc: async () => ({}),
} }));
vi.mock('../../context/TenantContext', () => ({
  useTenant: () => ({ currentTenantId: 't1', currentTenant: { plan: 'PRO' }, businessProfile: { state: 'Kerala', tax_mode: 'EXCLUSIVE', name: 'Test Shop' } }),
}));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: state.notify }) }));
vi.mock('../../hooks/useSales', () => ({
  useSales: () => ({
    clients: state.clients, sales: [], invoices: state.invoices,
    placeSale: state.placeSale, addWaitingInvoice: vi.fn(), processSalesReturn: vi.fn(), settleSale: vi.fn(),
  }),
}));
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: [] }) }));
vi.mock('../../hooks/useEstimates', () => ({ useEstimates: () => ({ create: state.createEstimate, createInvoiceOnly: state.createInvoiceOnly }) }));
vi.mock('../../hooks/usePeople', () => ({ usePeople: () => ({ recordClientPayment: vi.fn() }) }));
vi.mock('../../lib/offline/hookAdapter', () => ({ isElectron: () => false }));
vi.mock('../../lib/offline/mode', () => ({ localFirstEnabled: () => false }));
vi.mock('../../lib/gstEngine', async (orig) => ({ ...(await orig()), shareToWhatsApp: (...a) => state.share(...a) }));
// The full-screen viewer portals and lays out an A4 sheet; its words are enough here.
vi.mock('../../components/invoice/InvoiceTemplate', () => ({
  default: ({ title, subtitle, invoice }) => <div data-testid="created">{title}|{subtitle}|{invoice.invoice_number}</div>,
}));

globalThis.React = React;
const { MemoryRouter } = await import('react-router-dom');
const { default: CreateDocument } = await import('./CreateDocument.jsx');

const CLIENT = { id: 'c1', name: 'Client A', state: 'Kerala', gstin: '32ABCDE1234F1Z5' };
const SOURCE = {
  id: 'inv1', invoice_number: 'INV-0001', client_id: 'c1', invoice_date: '2026-12-01',
  items: [{ productId: 'p1', name: 'Rice', qty: 2, rate: 100, taxRate: 5, hsn_code: '1006' }],
};

let dom; let root; let act;
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.container, pred)[0];
const text = () => dom.container.textContent;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const click = async (el) => act(async () => { props(el).onClick({ preventDefault() {}, stopPropagation() {} }); });
const sw = () => find((n) => n.getAttribute?.('role') === 'switch' && n.getAttribute('aria-label') === 'Invoice only');
const buttonByText = (t) => find((n) => n.nodeName === 'BUTTON' && n.textContent.trim() === t);
const saveButton = () => buttonByText('Create invoice') || find((n) => n.nodeName === 'BUTTON' && /^Save /.test(n.textContent.trim()));

const mount = async (path) => {
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={[path]}><CreateDocument /></MemoryRouter>); });
};

beforeEach(async () => {
  dom = installMiniDom();
  ({ act } = await import('react'));
  state.clients = [CLIENT];
  state.invoices = [SOURCE];
  state.notify = vi.fn();
  state.share = vi.fn();
  state.placeSale = vi.fn(async () => ({ id: 'S1' }));
  state.lookup = vi.fn(async () => ({ data: null, error: null }));
  state.createEstimate = vi.fn(async () => ({ error: null, id: 'EST-1' }));
  state.createInvoiceOnly = vi.fn(async (id) => ({ error: null, id, number: 'MB-0042', created: true }));
});
afterEach(async () => {
  await act(async () => root?.unmount());
  root = null;
  dom.cleanup();
});

describe('Invoice only switch', () => {
  it('opens off on a sales invoice, with today\'s payment controls and no Manual bill chip', async () => {
    await mount('/documents/new?type=SALES_INVOICE&duplicate=inv1');
    expect(sw().getAttribute('aria-checked')).toBe('false');
    expect(text()).toContain('Make and print the invoice without changing stock or payments.');
    expect(text()).toContain('Mark paid');
    expect(text()).toContain('Create sales invoice');
    expect(buttonByText('Manual bill')).toBeUndefined();
  });

  it('is not shown on other document types', async () => {
    await mount('/documents/new?type=QUOTATION');
    expect(sw()).toBeUndefined();
  });

  it('switch on: payment controls go, wording changes, save goes the manual path and never placeSale', async () => {
    await mount('/documents/new?type=SALES_INVOICE&duplicate=inv1');
    await click(sw());
    expect(sw().getAttribute('aria-checked')).toBe('true');
    expect(text()).toContain('Stock and payments will not change.');
    expect(text()).not.toContain('Mark paid');
    expect(text()).toContain('No payment is kept on this invoice');
    expect(text()).toContain('Needed for an invoice');
    expect(text()).toContain('Create invoice');

    await click(saveButton());
    expect(state.placeSale).not.toHaveBeenCalled();
    expect(state.createEstimate).not.toHaveBeenCalled();
    expect(state.createInvoiceOnly).toHaveBeenCalledTimes(1);
    const [id, row] = state.createInvoiceOnly.mock.calls[0];
    expect(id).toMatch(/^EST/);
    // Number, type and status are the server's.
    expect(row).not.toHaveProperty('estimate_number');
    expect(row).not.toHaveProperty('doc_type');
    expect(row.client_id).toBe('c1');
    expect(row.client_name).toBe('Client A');
    expect(row.estimate_date).toMatch(/^\d{4}-\d{2}-\d{2}$/);
    expect(row.grand_total).toBe(210);
    // The picked product's name is saved with the line (owner report, Dec 2026).
    expect(row.items.map((i) => i.name)).toEqual(['Rice']);
    expect(row.items[0].productId).toBe('p1');
    // The created invoice shows the server's number.
    expect(text()).toContain('MB-0042');
    // No payment field travels with it.
    expect(row).not.toHaveProperty('paidAmount');
    expect(row).not.toHaveProperty('paid_amount');
    // Created state: Print and Share, on the invoice layout.
    expect(text()).toContain('Invoice created');
    expect(text()).toContain('Stock not changed');
    expect(state.share).not.toHaveBeenCalled();
  });

  it('switch off saves the real sale as today', async () => {
    await mount('/documents/new?type=SALES_INVOICE&duplicate=inv1');
    await click(saveButton());
    expect(state.createEstimate).not.toHaveBeenCalled();
    expect(state.createInvoiceOnly).not.toHaveBeenCalled();
    expect(state.placeSale).toHaveBeenCalledTimes(1);
  });

  it('a sales invoice is saved marked, with each price after its line discount', async () => {
    state.invoices = [{ ...SOURCE, items: [{ ...SOURCE.items[0], discountPercent: 10 }] }];
    await mount('/documents/new?type=SALES_INVOICE&duplicate=inv1');
    await click(saveButton());
    const [sale] = state.placeSale.mock.calls[0];
    // Without the mark a return of this bill gives back no GST; with a price
    // before the discount it would give back more than was paid.
    expect(sale.gstAfterDiscount).toBe(true);
    expect(sale.items[0].price * (1 + sale.items[0].taxRate / 100) * sale.items[0].quantity).toBeCloseTo(sale.totalAmount, 0);
  });

  it('a sale that may have saved: closing the message does not offer Save again', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    state.placeSale = vi.fn(async () => ({ error: { message: '', status: 504 } }));
    await mount('/documents/new?type=SALES_INVOICE&duplicate=inv1');
    await click(saveButton());
    expect(text()).toContain("Couldn't confirm");
    await click(find((n) => n.nodeName === 'BUTTON' && n.getAttribute('aria-label') === 'Dismiss'));
    expect(text()).not.toContain("Couldn't confirm");
    expect(text()).toContain('It may already be saved');
    expect(props(saveButton()).disabled).toBe(true);
    await click(saveButton());
    expect(state.placeSale).toHaveBeenCalledTimes(1);
    err.mockRestore();
  });

  it('"Check if it saved": not there keeps the document and Save resends the SAME id', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    state.placeSale = vi.fn()
      .mockResolvedValueOnce({ error: { message: '', status: 502 } })
      .mockResolvedValueOnce({ id: 'S1' });
    await mount('/documents/new?type=SALES_INVOICE&duplicate=inv1');
    await click(saveButton());
    expect(text()).toContain('Your document is kept here');
    await click(buttonByText('Check if it saved'));
    const [table, id] = state.lookup.mock.calls[0];
    expect(table).toBe('sales');
    expect(id).toBe(state.placeSale.mock.calls[0][0].id);
    expect(text()).toContain('It did not save. Your document is still here');
    expect(props(saveButton()).disabled).toBe(false);
    expect(text()).toContain('Rice');
    await click(saveButton());
    expect(state.placeSale.mock.calls[1][0].id).toBe(id);
    err.mockRestore();
  });

  it('"Check if it saved": found says so and opens the list', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    state.placeSale = vi.fn(async () => ({ error: { message: '', status: 504 } }));
    state.lookup = vi.fn(async (_t, v) => ({ data: { id: v }, error: null }));
    await mount('/documents/new?type=SALES_INVOICE&duplicate=inv1');
    await click(saveButton());
    await click(buttonByText('Check if it saved'));
    expect(state.notify).toHaveBeenCalledWith(expect.stringMatching(/^It was saved\./), 'success');
    expect(state.placeSale).toHaveBeenCalledTimes(1);
    err.mockRestore();
  });

  it('switching the document type drops the last type\'s try: new id, no hold', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    state.placeSale = vi.fn(async () => ({ error: { message: '', status: 504 } }));
    await mount('/documents/new?type=SALES_INVOICE&duplicate=inv1');
    await click(saveButton());
    expect(text()).toContain('It may already be saved');
    const saleId = state.placeSale.mock.calls[0][0].id;
    await click(buttonByText('Quotation'));
    expect(text()).not.toContain('It may already be saved');
    expect(props(saveButton()).disabled).toBe(false);
    await click(saveButton());
    expect(state.createEstimate).toHaveBeenCalledTimes(1);
    const estId = state.createEstimate.mock.calls[0][0].id;
    expect(estId).toMatch(/^EST/);
    expect(estId).not.toBe(saleId);
    err.mockRestore();
  });

  it('a same-id resend refused as a duplicate, found on read-back, is "already saved"', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    state.createEstimate = vi.fn()
      .mockResolvedValueOnce({ error: { message: '', status: 502 } })
      .mockResolvedValueOnce({ error: { code: '23505', message: 'duplicate key value violates unique constraint "estimates_pkey"' } });
    let found = false;
    state.lookup = vi.fn(async (_t, v) => ({ data: found ? { id: v } : null, error: null }));
    // a quotation needs a party and a line: start from the duplicate source's
    await mount('/documents/new?type=SALES_INVOICE&duplicate=inv1');
    await click(buttonByText('Quotation'));
    await click(saveButton());
    expect(text()).toContain('It may already be saved');
    await click(buttonByText('Check if it saved'));
    expect(text()).toContain('It did not save');
    found = true;    // the first try lands late
    await click(saveButton());
    const [first, second] = state.createEstimate.mock.calls.map((c) => c[0].id);
    expect(second).toBe(first);
    expect(state.lookup).toHaveBeenLastCalledWith('estimates', first);
    expect(state.notify).toHaveBeenCalledWith(expect.stringMatching(/already saved by the earlier try/), 'success');
    expect(text()).not.toMatch(/duplicate key/i);
    err.mockRestore();
  });

  it('customer is required: no party, nothing is saved and it says so', async () => {
    state.invoices = [];
    await mount('/documents/new?type=SALES_INVOICE');
    await click(sw());
    await click(saveButton());
    expect(state.createInvoiceOnly).not.toHaveBeenCalled();
    expect(state.placeSale).not.toHaveBeenCalled();
    expect(text()).toContain('Add a party and at least one item to save');
  });

  it('a save the server refuses shows the real reason', async () => {
    state.createInvoiceOnly = vi.fn(async (id) => ({ error: new Error('permission denied for function create_invoice_only'), id }));
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    await mount('/documents/new?type=MANUAL_INVOICE&duplicate=inv1');
    await click(saveButton());
    expect(text()).toContain('permission denied for function create_invoice_only');
    expect(text()).not.toContain('Invoice created');
    expect(err).toHaveBeenCalled();
    err.mockRestore();
  });
});

describe('Invoice only running number: retry and offline', () => {
  it('a retry after an unconfirmed save resends the SAME id; the server answers with the number it gave', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    state.createInvoiceOnly = vi.fn()
      .mockImplementationOnce(async (id) => ({ error: new TypeError('Failed to fetch'), id }))
      .mockImplementationOnce(async (id) => ({ error: null, id, number: 'MB-0007', created: false }));
    await mount('/documents/new?type=MANUAL_INVOICE&duplicate=inv1');
    await click(saveButton());
    // Offline / dropped: not claimed lost, not given a number.
    expect(text()).toContain("Couldn't confirm this invoice");
    expect(text()).not.toContain('Invoice created');
    await click(saveButton());
    const [a, b] = state.createInvoiceOnly.mock.calls;
    expect(b[0]).toBe(a[0]);
    expect(state.notify).toHaveBeenCalledWith('This invoice was already saved as MB-0007.', 'success');
    expect(text()).not.toContain('Invoice created');
    err.mockRestore();
  });
});

describe('Old Manual bill links', () => {
  it.each(['MANUAL_INVOICE', 'MANUAL_BILL'])('?type=%s lands on Sales invoice with Invoice only on', async (t) => {
    await mount(`/documents/new?type=${t}`);
    expect(sw().getAttribute('aria-checked')).toBe('true');
    const pressed = find((n) => n.nodeName === 'BUTTON' && n.getAttribute('aria-pressed') === 'true');
    expect(pressed.textContent).toBe('Sales invoice');
    expect(text()).toContain('Create invoice');
    expect(text()).toContain('Invoice only');
  });
});
