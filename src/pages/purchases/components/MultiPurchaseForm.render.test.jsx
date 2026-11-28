import React from 'react';
import { describe, it, expect } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

/**
 * The GST rate field on a purchase line exists only when the database stores
 * purchase tax (usePurchases.taxColumns). Without it the form is unchanged.
 */
globalThis.React = React;
const { default: MultiPurchaseForm } = await import('./MultiPurchaseForm.jsx');

const products = [{ id: 'p1', name: 'Taxed item', unit: 'PCS', stock: 3, taxRate: 18, tax_rate: 18 }];
const suppliers = [{ id: 's1', name: 'Kerala supplier', gstin: '32AAAAA0000A1Z5' }];
const business = { gst_no: '32CCCCC2222C1Z7', state: 'Kerala', tax_mode: 'INCLUSIVE' };
const render = (props) => renderToStaticMarkup(
  <MultiPurchaseForm products={products} suppliers={suppliers} onSave={async () => ({ ok: true })}
    onCreateProduct={async () => null} initialProductId="p1" business={business} {...props} />,
);

describe('purchase form GST rate', () => {
  it('is absent when the database does not store purchase tax', () => {
    const out = render({ taxEnabled: false });
    expect(out).not.toContain('GST rate, percent');
    expect(out).not.toContain('data-testid="bill-gst"');
  });

  it('is shown, prefilled from the product, when it does', () => {
    const out = render({ taxEnabled: true });
    expect(out).toMatch(/aria-label="GST rate, percent"[^>]*value="18"|value="18"[^>]*aria-label="GST rate, percent"/);
  });

  it('a product with no taxRate prefills nothing, never the tax_rate default of 18', () => {
    const out = renderToStaticMarkup(
      <MultiPurchaseForm products={[{ id: 'p2', name: 'Plain', unit: 'PCS', tax_rate: 18 }]} suppliers={suppliers}
        onSave={async () => ({ ok: true })} onCreateProduct={async () => null} initialProductId="p2"
        business={business} taxEnabled />,
    );
    expect(out).toContain('GST rate, percent');
    expect(out).not.toMatch(/aria-label="GST rate, percent"[^>]*value="18"/);
  });
});
