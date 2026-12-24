import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';

/** New purchase: a code two products carry asks which one; it never picks. Same rule as the till. */
globalThis.React = React;

const PRODUCTS = [
  { id: 's40', name: 'Soap 40', barcode: '8901', sellingPrice: 40, costPrice: 30, stock: 4 },
  { id: 's55', name: 'Soap 55', barcode: '08901', sellingPrice: 55, costPrice: 41, stock: 9 },
  { id: 't', name: 'Towel', barcode: '7702', sellingPrice: 90 },
];
let dom; let root; let act; let saved;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c) || {}, c)) out.push(c); all(c, test, out); } } return out; };
const find = (test) => all(dom.container, test)[0];
const text = () => dom.container.textContent;
const code = () => find((p) => p['aria-label'] === 'Barcode');
const choice = (name) => find((p, el) => p['data-choice'] && el.textContent.includes(name));
const type = async (value) => {
  await act(async () => props(code()).onChange({ target: { value } }));
  await act(async () => props(code()).onKeyDown({ key: 'Enter', preventDefault() {} }));
};
const leave = () => act(async () => props(code()).onBlur({ target: { value: props(code()).value } }));
const submit = () => act(async () => props(find((p) => p.onSubmit)).onSubmit({ preventDefault() {} }));

beforeEach(async () => {
  dom = installMiniDom();
  saved = vi.fn(async () => ({ ok: true }));
  vi.stubGlobal('alert', vi.fn());
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { default: MultiPurchaseForm } = await import('./MultiPurchaseForm');
  root = createRoot(dom.container);
  await act(async () => root.render(<MultiPurchaseForm products={PRODUCTS} suppliers={[{ id: 'sup', name: 'Supplier' }]}
    business={{}} onSave={saved} onCreateProduct={async () => null} />));
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.unstubAllGlobals(); });

describe('a barcode on a new purchase', () => {
  it('one product on the code: matched, as before', async () => {
    await type('7702');
    expect(text()).toContain('Matched');
    expect(choice('Towel')).toBeUndefined();
  });

  it('no product on the code: not found, as before', async () => {
    await type('999');
    expect(text()).toContain('Not found');
  });

  it('two on the code: neither is taken, both are listed, and the one clicked stays', async () => {
    await type('8901');
    expect(text()).not.toContain('Matched');
    expect(text()).toContain('2 products have this code. Choose one.');
    expect(choice('Soap 40')).toBeTruthy();
    expect(choice('Towel')).toBeUndefined();
    await act(async () => props(choice('Soap 40')).onClick());
    expect(text()).toContain('Matched');
    expect(text()).toContain('last ₹30');
    await leave(); // the box is left after the choice: it does not ask again
    expect(text()).toContain('last ₹30');
    expect(choice('Soap 55')).toBeUndefined();
  });

  it('a line that had another product does not keep it while it asks', async () => {
    await type('7702');
    await type('8901');
    expect(text()).toContain('Choose one.');
    expect(text()).not.toContain('Matched');
    expect(text()).not.toContain('Stock 0');
  });

  it('the bill is not saved while a line still asks', async () => {
    await type('8901');
    await submit();
    expect(globalThis.alert).toHaveBeenCalledWith('Line 1: 2 products have this code. Choose one.');
    expect(saved).not.toHaveBeenCalled();
  });
});
