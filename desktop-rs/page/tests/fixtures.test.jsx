/**
 * Makes tests/web-invoices.json: what the web prints for these invoices, so the desktop's
 * PDF can be held against it word by word. Not part of any CI run. From the repo root, after `npm ci`:
 *
 *   npx vitest run --root . --config desktop-rs/page/tests/vitest.config.js
 *
 * Sample shops and figures only.
 */
import { it, expect } from 'vitest';
import fs from 'node:fs';
import path from 'node:path';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import InvoiceModel, { modelData, INVOICE_MODEL_BODIES } from '../../../src/components/invoice/invoiceModels';

const shop = {
  name: 'Sample Store സാമ്പിൾ', address: '12 Market Road, Thrissur, Kerala 680001', phone: '9000000001', email: 'shop@example.com',
  gst_no: '32ABCDE1234F1Z5', state: 'Kerala', state_code: '32', tax_mode: 'EXCLUSIVE', upi_id: 'sample@upi',
  bank_name: 'Sample Bank', account_no: '000111222333', ifsc_code: 'SMPL0000001',
};
const client = { name: 'ശ്രീലക്ഷ്മി സ്റ്റോഴ്സ്', address: 'Main Road, Kunnamkulam', gst_no: '32XYZAB9876C1Z2', state: 'Kerala', contact: '9000000002', outstanding_balance: 1500.5 };
const items = [
  { name: 'Rice അരി', hsn_code: '1006', unit: 'KG', qty: 5, rate: 52, taxRate: 0 },
  { name: 'Coconut oil വെളിച്ചെണ്ണ', hsn_code: '1513', unit: 'L', qty: 1.25, rate: 210.4, taxRate: 5, note: 'Cold pressed' },
  { name: 'Glass tumbler', hsn_code: '7013', qty: 12, rate: 1025.5, taxRate: 18, discountPercent: 5 },
];
const invoice = { invoice_number: 'C1/26-27/194', invoice_date: '2026-12-17', due_date: '2027-01-16', place_of_supply: 'Kerala', items, grand_total: 14997, round_off: 0.27, paid_amount: 5000, eway_no: '331000000001', vehicle_no: 'KL-08-AA-0001' };
const cases = {
  'tax invoice': { invoice, business: shop, client },
  'other state, everything on': {
    invoice: { ...invoice, is_interstate: true, place_of_supply: 'Tamil Nadu', reverse_charge: true, paid_amount: 0, round_off: -0.4 },
    business: shop, client: { ...client, state: 'Tamil Nadu', gst_no: '' },
    printPrefs: { invOpts: { desc: true, partyBalance: true, taxSummary: 'beside' }, customFields: [{ label: 'PO no.', value: '77' }], docTexts: { invFooter: 'Thank you', signLabel: 'Proprietor', invTerms: 'Pay in 30 days.\nNo returns.' } },
  },
  'almost everything off': {
    invoice: { ...invoice, eway_no: '', vehicle_no: '', due_date: null, paid_amount: 14997, payment_status: 'PAID' }, business: shop, client,
    printPrefs: { invOpts: { phone: false, words: false, terms: false, sign: false, upiQr: false, bank: false, discountCol: false, unitCol: false, taxSummary: 'off', thanks: false } },
  },
  'bill of supply': { invoice, business: { ...shop, gst_registration_type: 'COMPOSITION' }, client },
  'no GST, no client': { invoice: { ...invoice, place_of_supply: '' }, business: { ...shop, gst_no: '', tax_mode: 'NONE' }, client: null },
  'union territory': { invoice, business: { ...shop, state: 'Chandigarh', state_code: '04' }, client: { ...client, state: 'Chandigarh' } },
  'discounted bill, GST after it': { invoice: { ...invoice, sale_id: 'S1', grand_total: 14870, round_off: 0, sale_discount: 107.5, sale_gst_after_discount: true }, business: shop, client },
  'discounted bill, GST before it': { invoice: { ...invoice, sale_id: 'S1', grand_total: 14890, round_off: 0, sale_discount: 107.5 }, business: shop, client },
};
const text = (html) => html.replace(/<svg.*?<\/svg>/gs, ' ').replace(/<[^>]*>/g, ' ')
  .replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&#x27;/g, "'").replace(/&quot;/g, '"').split(/\s+/).filter(Boolean);

it('writes what the web prints', () => {
  const out = Object.entries(cases).map(([name, c]) => ({
    name,
    data: modelData(c),
    words: Object.fromEntries(INVOICE_MODEL_BODIES.map((m) => [m, text(renderToStaticMarkup(<InvoiceModel model={m} {...c} />))])),
  }));
  fs.writeFileSync(path.resolve('desktop-rs/page/tests/web-invoices.json'), JSON.stringify(out, null, 1) + '\n');
  expect(out.length).toBe(8);
});
