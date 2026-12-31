import React from 'react';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

/**
 * A client as the clients table holds one: `phone` is the number, `contact`
 * the contact person's name, `gstin` the GSTIN. Old rows may have the number
 * in `contact`, and imported ones the GSTIN in `gst_no`.
 */
vi.mock('./supabase', () => ({ supabase: {} }));
vi.mock('react-dom', async (orig) => ({ ...(await orig()), createPortal: (el) => el }));
globalThis.React = React;
const { shareToWhatsApp } = await import('./gstEngine');
const { buildInvoicePrintData } = await import('./invoicePrintData');
const { ledgerXml } = await import('./tallyExport');
const { default: InvoiceTemplate } = await import('../components/invoice/InvoiceTemplate');
const { INVOICE_LAYOUTS, DEFAULT_INV_OPTS, DEFAULT_DOC_TEXTS } = await import('../components/invoice/invoiceLayouts');

const CLIENT = { name: 'Test Buyer', contact: 'Ravi Kumar', phone: '90000 00001', gstin: '32AAAAA0000A1Z5' };
const OLD = { name: 'Old Buyer', contact: '9000000002', gst_no: '29BBBBB0000B1Z5' };
const INV = { invoice_number: 'INV-1', invoice_date: '2026-12-10', items: [{ name: 'A', qty: 1, rate: 100 }], grand_total: 100 };

afterEach(() => vi.unstubAllGlobals());
/** window.open is stubbed: nothing is opened or sent. */
const share = (client) => {
  let url = '';
  vi.stubGlobal('window', { open: (u) => { url = u; } });
  shareToWhatsApp(INV, client, { name: 'Shop' });
  return { to: url.split('?')[0], text: decodeURIComponent(url.split('?text=')[1]) };
};

describe('WhatsApp share', () => {
  it('goes to the phone number with the client\'s GSTIN', () => {
    const s = share(CLIENT);
    expect(s.to).toBe('https://wa.me/919000000001');
    expect(s.text).toContain('GSTIN: 32AAAAA0000A1Z5');
  });
  it('an old row: number in contact, GSTIN in gst_no', () => {
    const s = share(OLD);
    expect(s.to).toBe('https://wa.me/919000000002');
    expect(s.text).toContain('GSTIN: 29BBBBB0000B1Z5');
  });
  it('a contact person and no phone: no number, not the name\'s digits', () => {
    expect(share({ name: 'N', contact: 'Counter 2' }).to).toBe('https://wa.me/');
  });
});

describe('the buyer\'s phone on a bill', () => {
  const phone = (client) => buildInvoicePrintData({ invoice: INV, business: {}, client }).buyer.phone;
  it('is the number, never the contact person', () => {
    expect(phone(CLIENT)).toBe('90000 00001');
    expect(phone(OLD)).toBe('9000000002');
    expect(phone({ name: 'N', contact: 'Ravi Kumar' })).toBe('');
  });
  it('the classic template', () => {
    const html = renderToStaticMarkup(<InvoiceTemplate previewMode invoice={INV} businessProfile={{ name: 'Shop' }} client={CLIENT} onClose={() => {}} />);
    expect(html).toContain('90000 00001');
    expect(html).not.toContain('Ravi Kumar');
  });
  it.each(Object.keys(INVOICE_LAYOUTS))('%s layout', (key) => {
    const Layout = INVOICE_LAYOUTS[key];
    const html = renderToStaticMarkup(<Layout d={{ business: {}, client: CLIENT, items: [], invoice: {}, totals: {}, words: "", custom: [] }} opts={DEFAULT_INV_OPTS} texts={DEFAULT_DOC_TEXTS} />);
    expect(html).not.toContain('Ravi Kumar');
  });
});

describe('Tally party ledger', () => {
  it('carries the GSTIN from gstin, or gst_no on an old row', () => {
    expect(ledgerXml(CLIENT)).toContain('<PARTYGSTIN>32AAAAA0000A1Z5</PARTYGSTIN>');
    expect(ledgerXml(OLD)).toContain('<PARTYGSTIN>29BBBBB0000B1Z5</PARTYGSTIN>');
    expect(ledgerXml({ name: 'N' })).not.toContain('PARTYGSTIN');
  });
});
