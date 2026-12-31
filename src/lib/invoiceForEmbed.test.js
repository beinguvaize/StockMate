import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { invoiceForEmbed } from './invoiceForEmbed';

// A small stand-in for the reads the page makes: eq and is(null) filters over
// rows, one row or null back.
const db = (tables, fail = {}) => ({
  from: (table) => {
    let rows = tables[table] || [];
    const q = {
      select: () => q,
      eq: (c, v) => { rows = rows.filter((r) => r[c] === v); return q; },
      is: (c, v) => { rows = rows.filter((r) => (r[c] ?? null) === v); return q; },
      maybeSingle: async () => (fail[table] ? { data: null, error: fail[table] } : { data: rows[0] || null, error: null }),
    };
    return q;
  },
});

const AUTO = { id: 'INV-S1', sale_id: 'S1', invoice_number: 'INV-0001', deleted_at: '2026-12-11' };
const GST = { id: 'INV-INV-2026-27-0002', sale_id: 'S1', invoice_number: 'INV/2026-27/0002', deleted_at: null };
const BILL = { id: 'S1', invoice_id: GST.id, deleted_at: null };

describe('the invoice a /embed/invoice link shows', () => {
  it('a live invoice: itself', async () => {
    const live = { ...AUTO, deleted_at: null };
    expect(await invoiceForEmbed(db({ invoices: [live, GST], sales: [BILL] }), 'INV-S1')).toBe(live);
  });
  it('an automatic invoice the GST invoice replaced: the GST invoice', async () => {
    expect(await invoiceForEmbed(db({ invoices: [AUTO, GST], sales: [BILL] }), 'INV-S1')).toBe(GST);
  });
  it('a deleted bill stays not found', async () => {
    expect(await invoiceForEmbed(db({ invoices: [AUTO, GST], sales: [{ ...BILL, deleted_at: 'x' }] }), 'INV-S1')).toBe(null);
  });
  it('a deleted GST invoice stays not found', async () => {
    expect(await invoiceForEmbed(db({ invoices: [AUTO, { ...GST, deleted_at: 'x' }], sales: [BILL] }), 'INV-S1')).toBe(null);
    expect(await invoiceForEmbed(db({ invoices: [{ ...GST, deleted_at: 'x' }], sales: [BILL] }), GST.id)).toBe(null);
  });
  it('a bill with no GST invoice, another bill\'s invoice, an unknown id: not found', async () => {
    expect(await invoiceForEmbed(db({ invoices: [AUTO], sales: [{ ...BILL, invoice_id: null }] }), 'INV-S1')).toBe(null);
    expect(await invoiceForEmbed(db({ invoices: [AUTO, { ...GST, sale_id: 'S2' }], sales: [BILL] }), 'INV-S1')).toBe(null);
    expect(await invoiceForEmbed(db({ invoices: [GST], sales: [BILL] }), 'S1')).toBe(null);
  });
  it('a read that fails says why, never "not found"', async () => {
    const boom = new Error('no connection');
    await expect(invoiceForEmbed(db({}, { invoices: boom }), 'INV-S1')).rejects.toBe(boom);
    await expect(invoiceForEmbed(db({ invoices: [AUTO] }, { sales: boom }), 'INV-S1')).rejects.toBe(boom);
  });
  it('the page reads its invoice through it', () => {
    const page = readFileSync(new URL('../pages/embed/InvoiceEmbed.jsx', import.meta.url), 'utf8');
    expect(page).toContain('await invoiceForEmbed(supabase, invoiceId)');
  });
});
