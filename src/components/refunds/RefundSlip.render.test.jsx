import React from 'react';
import { describe, it, expect } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import RefundSlip from './RefundSlip';

/** The refund slip follows the shop's bill settings, like the bill does. */
globalThis.React = React;

const REFUND = { id: 'ref-1', amount: 250, method: 'CASH', date: '2026-12-20', created_at: '2026-12-20T06:10:00Z', return_id: 'RET-9', notes: 'Torn pack' };
const SHOP = { name: 'Sample Traders', address: '1 Test Street', phone: '0000000000', gst_no: '29AAAAA0000A1Z5' };
const slip = (bill_settings, shop = SHOP) => renderToStaticMarkup(
  <RefundSlip bare refund={REFUND} clientName="Test Buyer" business={{ ...shop, bill_settings }} />,
);

describe('RefundSlip and bill_settings', () => {
  it('nothing saved: shows every part the bill shows', () => {
    for (const settings of [undefined, null, {}]) {
      const t = slip(settings);
      for (const w of ['Sample Traders', '1 Test Street', 'Ph: 0000000000', 'GSTIN: 29AAAAA0000A1Z5', 'Test Buyer', '20 Dec 2026', 'Thank You for Your Business!']) expect(t).toContain(w);
      expect(t).toContain('width:302px');
    }
  });

  it.each([
    ['show_business_name', 'Sample Traders'], ['show_address', '1 Test Street'], ['show_phone', '0000000000'],
    ['show_gstin', '29AAAAA0000A1Z5'], ['show_date', '20 Dec 2026'], ['show_customer_name', 'Test Buyer'],
    ['show_footer', 'Thank You for Your Business!'],
  ])('%s off hides only that', (key, words) => {
    const t = slip({ [key]: false });
    expect(t).not.toContain(words);
    for (const w of ['REFUND SLIP', 'Paid back', '250.00', 'Torn pack', 'Ref ref-1', 'Received by']) expect(t).toContain(w);
  });

  it('uses the shop\'s own footer, prefixes and paper width', () => {
    const t = slip({ footer_message: 'Come again', labels: { phone: 'Call', gstin: 'GST No' }, paper_width: '58' });
    for (const w of ['Come again', 'Call 0000000000', 'GST No 29AAAAA0000A1Z5', 'width:219px']) expect(t).toContain(w);
  });

  it('keeps its own title whatever the bill is called', () => {
    const t = slip({ bill_title: 'ESTIMATE' });
    expect(t).toContain('REFUND SLIP');
    expect(t).not.toContain('ESTIMATE');
    expect(t).not.toContain('TAX INVOICE');
  });

  it('a shop with no phone or GSTIN prints no empty prefix', () => {
    const t = slip({}, { name: 'Sample Traders' });
    expect(t).not.toContain('Ph:');
    expect(t).not.toContain('GSTIN');
  });
});
