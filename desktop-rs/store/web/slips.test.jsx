/**
 * Makes web-slips.json: what the web's one receipt design prints for these bills, right after the sale and
 * as a reprint, so the till's slip can be held against it word by word (../src/slip_tests.rs). Not part of
 * any CI run. From the repo root, after `npm ci`:
 *
 *   npx vitest run --root . --config desktop-rs/store/web/vitest.config.js
 *
 * Sample shops and figures only.
 */
import { it, expect } from 'vitest';
import fs from 'node:fs';
import path from 'node:path';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';
import POSReceipt from '../../../src/components/invoice/POSReceipt';
import { slipSnapshot, slipReceipt } from '../../../src/pages/sales/lib/slipSnapshot';
import { slipSettings } from '../../../src/pages/sales/lib/slipSettings';
import { saleToInvoice } from '../../../src/lib/saleToInvoice';

const shop = {
  tenant_id: 'test', name: 'Malabar Fresh Mart', address: '12 Test Road, Kozhikode', phone: '90000 00000', gst_no: '32AAAAA0000A1Z5',
  upi_id: 'sample@upi', tax_mode: 'EXCLUSIVE', invoice_terms: 'Payment due within 15 days. Goods once sold are not taken back.\nSubject to Kozhikode courts.\nA third line.',
};
const client = { id: 'c1', name: 'Anitha Stores', gstin: '32BBBBB0000B1Z5', outstanding_balance: 293.18 };
const items = [
  { name: 'Cashew nuts (loose)', quantity: 0.25, price: 960, taxRate: 5 },
  { name: 'Fresh milk 500 ml', quantity: 4, price: 28, taxRate: 0 },
  { name: 'Coconut oil 1 L', quantity: 1, price: 248, taxRate: 5 },
];
const credit = { items, discount: 30, tax: 23.18, totalAmount: 593.18, paidAmount: 300, paymentStatus: 'PARTIAL' };
const paid = { items, discount: 0, tax: 24.4, totalAmount: 624.4, paidAmount: 624.4, paymentStatus: 'PAID' };
const inclusive = { items, discount: 30, tax: 22.08, totalAmount: 570, paidAmount: 570, paymentStatus: 'PAID' };
const inclusivePlain = { items, discount: 0, tax: 23.24, totalAmount: 600, paidAmount: 600, paymentStatus: 'PAID' };
const plain = { items, discount: 0, tax: 0, totalAmount: 600, paidAmount: 600, paymentStatus: 'PAID' };
const SWITCHES = ['show_business_name', 'show_address', 'show_phone', 'show_gstin', 'show_customer_name', 'show_customer_gstin', 'show_bill_no', 'show_date',
  'show_tax_breakdown', 'show_upi', 'show_discount', 'show_party_balance', 'show_payment_status', 'show_footer', 'show_terms'];
const own = {
  show_address: false, show_phone: false, bill_title: 'Sale Bill', footer_message: 'നന്ദി! വീണ്ടും വരിക.',
  labels: { billTo: 'M/s', gstin: 'GST No', subtotal: 'Items total', total: 'To pay', phone: 'Call' },
};
const cases = {
  'nothing set': { sale: credit },
  'everything on': { sale: credit, settings: { ...Object.fromEntries(SWITCHES.map((k) => [k, true])), bill_title: 'TAX INVOICE' } },
  'own words': { sale: credit, settings: own },
  'tax breakdown off': { sale: credit, settings: { show_tax_breakdown: false, bill_title: 'Bill' } },
  'discount off': { sale: credit, settings: { show_discount: false, bill_title: 'Bill' } },
  'tax breakdown and discount off': { sale: credit, settings: { show_tax_breakdown: false, show_discount: false, bill_title: 'Bill' } },
  'everything off': { sale: credit, settings: { ...Object.fromEntries(SWITCHES.map((k) => [k, false])), bill_title: 'Bill' } },
  'null and text switches': { sale: credit, settings: { show_address: null, show_phone: '', show_gstin: '', show_date: 'no', bill_title: { a: 1 }, footer_message: 5, labels: { total: ' ', gstin: 7 } } },
  'older bills due': { sale: credit, settings: { bill_title: 'Bill' }, owes: 793.18 },
  'an advance': { sale: paid, settings: { bill_title: 'Bill' }, owes: -150 },
  'paid, nothing owed': { sale: paid, settings: { bill_title: 'Bill' }, owes: 0 },
  'walk-in': { sale: paid, settings: { bill_title: 'Bill' }, walkIn: true },
  'prices with GST, a discount': { sale: inclusive, settings: { bill_title: 'Bill' }, mode: 'INCLUSIVE', walkIn: true },
  'prices with GST': { sale: inclusivePlain, settings: { bill_title: 'Bill' }, mode: 'INCLUSIVE', walkIn: true },
  'no GST': { sale: plain, settings: { bill_title: 'Bill' }, mode: 'NONE', walkIn: true },
  'an old footer': { sale: paid, settings: { bill_title: 'Bill' }, print: { docTexts: { rcptFooter: 'Come again soon' } }, walkIn: true },
  'the old footer nobody typed': { sale: paid, settings: { bill_title: 'Bill' }, print: { docTexts: { rcptFooter: 'Thank you! Visit again.' } }, walkIn: true },
  void: { sale: { ...credit, paymentStatus: 'VOIDED' }, settings: { bill_title: 'Bill' } },
};
// What the till cannot draw is a picture (the barcode, the pay QR) or its caption.
const text = (html) => html.replace(/<svg.*?<\/svg>/gs, ' ').replace(/<div[^>]*>Scan to pay[^<]*<\/div>/g, ' ').replace(/<[^>]*>/g, ' ')
  .replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&#x27;/g, "'").replace(/&quot;/g, '"').split(/\s+/)
  .filter((w) => w && w !== '·' && !/^[-=]{4,}$/.test(w));

it('writes what the web prints', () => {
  const number = 'C1/26-27/1';
  const created_at = '2026-12-29T13:12:00Z';
  const out = Object.entries(cases).map(([name, c]) => {
    const mode = c.mode || 'EXCLUSIVE';
    const biz = { ...shop, tax_mode: mode, bill_settings: c.settings, print_settings: c.print };
    const who = c.walkIn ? null : { ...client, outstanding_balance: c.owes ?? client.outstanding_balance };
    const draw = (el) => text(renderToStaticMarkup(el));
    const snap = slipSnapshot({ saleData: { ...c.sale, id: number, clientId: who?.id, gstAfterDiscount: true, paymentMethod: 'CASH' }, clientName: who?.name, taxMode: mode, date: created_at });
    const first = slipReceipt(snap);
    const again = saleToInvoice({ ...c.sale, id: number, date: '2026-12-29', created_at, shopId: who?.id, gst_after_discount: true });
    return {
      name, mode, shop: biz, client: who, sale: c.sale,
      after: c.sale.paymentStatus === 'VOIDED' ? null
        : draw(<POSReceipt bare invoice={{ ...first.invoice, invoice_number: number }} client={first.client} slip={first.slip} businessProfile={{ ...biz, bill_settings: slipSettings(biz, 'test') }} />),
      reprint: draw(<POSReceipt bare invoice={{ ...again, invoice_number: number }} client={who || { name: 'Walk-in' }} businessProfile={biz} />),
    };
  });
  expect(out.every((c) => c.reprint.length > 20)).toBe(true);
  fs.writeFileSync(path.join(import.meta.dirname, 'web-slips.json'), `${JSON.stringify(out, null, 1)}\n`);
});
