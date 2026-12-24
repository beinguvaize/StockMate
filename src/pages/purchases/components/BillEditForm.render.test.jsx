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
    const selects = out.split('aria-label="GST rate, percent"').slice(1);
    expect(selects).toHaveLength(2);
    expect(selects[0]).toContain('<option value="12" selected="">12%</option>');
    expect(selects[1]).toContain('<option value="" selected="">Add</option>');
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

const { editStartState } = await import('./BillEditForm.jsx');

describe('bill edit: board 05', () => {
  const kl = { gst_no: '32CCCCC2222C1Z7', state: 'Kerala', tax_mode: 'EXCLUSIVE' };
  const noGst = {
    id: 'B2', bill_id: 'B2', date: '2026-11-18', supplier_id: 's1', payment_type: 'CREDIT', bill_no: 'MWT/2611/0377',
    lines: [
      { id: 'PUR-3', linked_product_id: 'p1', quantity: 20, total_amount: 9450 },
      { id: 'PUR-4', linked_product_id: 'p1', quantity: 24, total_amount: 3402 },
    ],
  };
  it('a bill with no GST starts on With GST, with the banner and the fill tile', () => {
    const out = renderToStaticMarkup(<BillEditForm {...props} bill={noGst} business={kl} taxEnabled billGst />);
    expect(out).toContain('No GST recorded on this bill.');
    expect(out).toContain('the bill total stays ₹12,852.00');
    expect(out).toContain('The saved amounts are the bill total, so GST is taken out of them.');
    expect(out).toContain('Fill rates from products');
    expect(out).toContain('not recorded');
    expect(out).toContain('Credit counted');
    expect(out).toContain('Save changes');
  });
  it('start state: saved choice wins; before GST shows the taxable value; round off comes off', () => {
    const s = editStartState([
      { total_amount: 945.4, taxable_amount: 900, tax_rate: 5, prices_include_gst: false, round_off: 0.4 },
    ], kl);
    expect(s.basis).toBe(false);
    expect(s.roundOff).toBe('0.4');
    expect(s.shown({ total_amount: 945.4, taxable_amount: 900, tax_rate: 5, prices_include_gst: false, round_off: 0.4 })).toBe('900');
    expect(s.shown({ total_amount: 100.4, prices_include_gst: true, round_off: 0.4 })).toBe('100');
    expect(editStartState([{ total_amount: 50 }], kl).basis).toBe(true);
    expect(editStartState([{ total_amount: 50, tax_rate: 5 }], kl).basis).toBe(false);
  });
  it('an older server: amounts as saved, no price choice', () => {
    const s = editStartState([{ total_amount: 945.4, taxable_amount: 900, prices_include_gst: false, round_off: 0.4 }], kl, false);
    expect(s.shown({ total_amount: 945.4, taxable_amount: 900, prices_include_gst: false, round_off: 0.4 })).toBe('945.4');
    const out = renderToStaticMarkup(<BillEditForm {...props} bill={noGst} business={kl} taxEnabled billGst={false} />);
    expect(out).not.toContain('Prices on the bill are');
  });
});
