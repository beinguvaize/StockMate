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
    expect(out).toContain('aria-label="GST rate, percent"');
    expect(out).toContain('<option value="18" selected="">18%</option>');
    expect(out).toContain('from product');
  });

  it('a product with no taxRate prefills nothing, never the tax_rate default of 18', () => {
    const out = renderToStaticMarkup(
      <MultiPurchaseForm products={[{ id: 'p2', name: 'Plain', unit: 'PCS', tax_rate: 18 }]} suppliers={suppliers}
        onSave={async () => ({ ok: true })} onCreateProduct={async () => null} initialProductId="p2"
        business={business} taxEnabled />,
    );
    expect(out).toContain('GST rate, percent');
    expect(out).not.toContain('<option value="18" selected="">');
    expect(out).toContain('<option value="" selected="">Add</option>');
  });
});

describe('purchase GST boards', () => {
  const kl = { gst_no: '32CCCCC2222C1Z7', state: 'Kerala', tax_mode: 'EXCLUSIVE' };
  it('board 01: GSTIN line, price choice, check block and credit, once the server is ready', () => {
    const out = render({ taxEnabled: true, billGst: true, business: kl, onSaveSupplierGstin: async () => ({}) });
    expect(out).toContain('Bill total, with GST');
    expect(out).toContain('Prices on the bill are');
    expect(out).toContain('As the supplier printed them. GST is added on top.');
    expect(out).toContain('GST %');
    expect(out).toContain('Check against the paper bill');
    expect(out).toContain('Round off');
    expect(out).toContain('Credit you can claim');
  });
  it('an older server: no price choice and no round off (the old call goes out)', () => {
    const out = render({ taxEnabled: true, billGst: false, business: kl });
    expect(out).not.toContain('Prices on the bill are');
    expect(out).not.toContain('Round off');
    expect(out).toContain('Check against the paper bill');
  });
  it('board 04: a no-GST shop sees the banner and no GST fields', () => {
    const out = render({ taxEnabled: true, billGst: true, business: { tax_mode: 'NONE' } });
    expect(out).toContain('Your shop is set to no GST');
    expect(out).not.toContain('GST rate, percent');
    expect(out).not.toContain('Check against the paper bill');
    expect(out).toContain('Grand total');
  });
  it('a composition shop: hidden like no-GST, with its own banner line', () => {
    const out = render({ taxEnabled: true, billGst: true, business: { ...kl, gst_registration_type: 'COMPOSITION' } });
    expect(out).toContain('composition scheme');
    expect(out).not.toContain('GST rate, percent');
  });
});
