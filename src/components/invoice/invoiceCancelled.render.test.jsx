import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { INVOICE_MODEL_IDS } from '../../lib/printSettings';

/** The A4 invoice of a cancelled bill asks for no money, in every design. Made-up data. */
vi.mock('react-dom', async (importOriginal) => ({ ...(await importOriginal()), createPortal: (el) => el }));
globalThis.React = React;
const { default: InvoiceTemplate } = await import('./InvoiceTemplate');

const SHOP = {
  name: 'Sample Traders', state: 'Karnataka', gst_no: '29AAAAA0000A1Z5', tax_mode: 'EXCLUSIVE', upi_id: 'sample@upi', bank_name: 'Sample Bank', account_no: '000111222', ifsc_code: 'SMPL0000001',
  invoice_terms: 'Goods once sold will not be taken back.', print_settings: { invOpts: { partyBalance: true }, forInvoice: { all: { invOpts: { partyBalance: true } } } },
};
const CLIENT = { id: 'c1', name: 'Test Buyer', state: 'Karnataka', outstanding_balance: 300 };
const print = (design, o) => renderToStaticMarkup(
  <InvoiceTemplate previewMode businessProfile={SHOP} client={CLIENT} onClose={() => {}} themeOverride={design}
    invoice={{
      id: 'INV-1', invoice_number: 'N-7', invoice_no: 'N-7', client_id: 'c1', invoice_date: '2026-12-10', due_date: '2026-12-29', status: 'ISSUED',
      items: [{ name: 'Rice', quantity: 1, price: 1000, taxRate: 5 }], grand_total: 1050, paid_amount: 200, payment_status: 'PARTIAL', ...o,
    }} />);
const text = (html) => html.replace(/<svg[\s\S]*?<\/svg>/g, '[svg]').replace(/<style[\s\S]*?<\/style>/g, '').replace(/<[^>]+>/g, '|')
  .replace('Payment due within agreed credit period.', ''); // the shop's terms are its own words
const ASKS = /balance|due|29[ /-](Dec|12)|Scan/i;
const PAY_TO = /pay to|bank|upi|000111222|SMPL0000001/i;

describe('the A4 invoice of a cancelled bill', () => {
  for (const design of ['classic', 'modern', 'compact', 'letterhead', ...INVOICE_MODEL_IDS]) {
    it(`${design}: no balance, no due date, no QR, no UPI or bank details`, () => {
      expect(text(print(design, {}))).toMatch(ASKS);
      expect(text(print(design, {}))).toMatch(PAY_TO);
      for (const o of [{}, { payment_status: 'UNPAID', paid_amount: 0 }, { payment_status: 'PAID', paid_amount: 1050 }]) {
        const html = text(print(design, { status: 'CANCELLED', ...o }));
        expect(html).not.toMatch(ASKS);
        expect(html).not.toMatch(PAY_TO);
        expect(html).toContain('N-7');
        expect(html).toMatch(/1,?050/);
      }
    });
  }
  it('the print window offers Share for a live one only', () => {
    vi.stubGlobal('document', { body: {} });
    const open = (status) => renderToStaticMarkup(
      <InvoiceTemplate businessProfile={SHOP} client={CLIENT} onClose={() => {}} onPrint={() => {}} onShare={() => {}}
        invoice={{ id: 'INV-1', invoice_number: 'N-7', invoice_date: '2026-12-10', status, items: [], grand_total: 1050, paid_amount: 0, payment_status: 'UNPAID' }} />);
    expect(open('ISSUED')).toContain('Share on WhatsApp');
    expect(open('CANCELLED')).not.toContain('Share on WhatsApp');
    expect(open('CANCELLED')).toContain('Print');
    vi.unstubAllGlobals();
  });
  it('a live one still has the pay QR', () => {
    const qr = /<svg height="(70|58)"/;
    for (const design of ['classic', 'model-modern']) {
      expect(print(design, {})).toMatch(qr);
      expect(print(design, { status: 'CANCELLED' })).not.toMatch(qr);
    }
  });
});
