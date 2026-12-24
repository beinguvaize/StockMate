import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { documentGst, documentFinalTotal } from '../../lib/documentTotals';

vi.mock('../../lib/supabase', () => ({ supabase: {} }));
globalThis.React = React;
const { default: EstimateEditor } = await import('./EstimateEditor.jsx');

const opened = (mode) => {
  const g = documentGst([{ productId: 'p1', name: 'Rice', qty: 2, rate: 105, disc: 0, taxRate: 5 }], true, 'Kerala', 'Kerala', mode);
  const est = { id: 'e', items: g.items, taxable_amount: g.taxable, tax_total: g.totalTax, round_off: g.roundOff, discount_total: 20, grand_total: documentFinalTotal(g, '50', '20') };
  return renderToStaticMarkup(<EstimateEditor estimate={est} businessProfile={{ state: 'Kerala', tax_mode: mode }} onSave={() => {}} onClose={() => {}} />);
};

describe('the editor shows the total the estimate was saved with', () => {
  it('prices with GST in them', () => expect(opened('INCLUSIVE')).toContain('₹240.00'));
  it('prices before GST: charges and discount are kept, and shown', () => {
    expect(opened('EXCLUSIVE')).toContain('₹251.00');
    expect(opened('EXCLUSIVE')).toContain('Charges less discount');
  });
});
