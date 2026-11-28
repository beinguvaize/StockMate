import React from 'react';
import { describe, it, expect } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { lineTaxKeys } from '../../../lib/purchaseLineTax';

/**
 * Editing a bill shows each line's SAVED GST rate, so the edit re-saves the
 * tax rather than losing it. Without the tax columns the form is unchanged.
 */
globalThis.React = React;
const { default: BillEditForm } = await import('./BillEditForm.jsx');

const bill = {
  id: 'B1', bill_id: 'B1', date: '2026-11-20', supplier_id: 's1', payment_type: 'CASH', bill_no: 'X1',
  lines: [
    { id: 'PUR-1', linked_product_id: 'p1', quantity: 10, total_amount: 1180, tax_rate: 12 },
    { id: 'PUR-2', linked_product_id: 'p1', quantity: 1, total_amount: 50, tax_rate: null },
  ],
};
const props = {
  bill, suppliers: [{ id: 's1', name: 'Supplier', gstin: '32AAAAA0000A1Z5' }],
  products: [{ id: 'p1', name: 'Item', taxRate: 18 }], onSave: () => {}, onCancel: () => {},
  business: { gst_no: '32CCCCC2222C1Z7', tax_mode: 'INCLUSIVE' },
};

describe('bill edit GST', () => {
  it('shows the saved rate, not the product rate, and blank where none was saved', () => {
    const out = renderToStaticMarkup(<BillEditForm {...props} taxEnabled />);
    const rates = [...out.matchAll(/aria-label="GST rate, percent"[^>]*value="([^"]*)"|value="([^"]*)"[^>]*aria-label="GST rate, percent"/g)]
      .map((m) => m[1] ?? m[2]);
    expect(rates).toEqual(['12', '']);
  });

  it('has no rate field when the database does not store purchase tax', () => {
    expect(renderToStaticMarkup(<BillEditForm {...props} />)).not.toContain('GST rate, percent');
  });

  it('a line with no rate sends no tax keys, so the server keeps what it saved', () => {
    expect(lineTaxKeys({})).toEqual({});
    expect(lineTaxKeys({ p_tax_rate: 12, p_taxable_amount: 1053.57, p_cgst_amount: 63.21, p_sgst_amount: 63.22, p_igst_amount: 0, p_itc_eligible: true, p_supplier_gstin: '32AAAAA0000A1Z5', p_place_of_supply: '32' }))
      .toEqual({ tax_rate: 12, taxable_amount: 1053.57, cgst_amount: 63.21, sgst_amount: 63.22, igst_amount: 0, itc_eligible: true, supplier_gstin: '32AAAAA0000A1Z5', place_of_supply: '32' });
  });
});
