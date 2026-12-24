import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/** New document: a scanned code finds its product; two on one code are listed, never picked. */
vi.mock('../ui/Dialog', () => ({ default: ({ header, children }) => <div>{header}{children}</div> }));
globalThis.React = React;

const PRODUCTS = [
  { id: 's40', name: 'Soap 40', barcode: '8901', sellingPrice: 40 }, { id: 's55', name: 'Soap 55', barcode: '08901', sellingPrice: 55 },
  { id: 't', name: 'Towel', barcode: '7702', sellingPrice: 90 },
];
let dom; let root; let act; let added;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c) || {}, c)) out.push(c); all(c, test, out); } } return out; };
const button = (text) => all(dom.container, (p, el) => !!p.onClick && el.textContent.trim().includes(text))[0];
const box = () => all(dom.container, (p) => p['aria-label'] === 'Search products')[0];
const scan = async (code) => {
  await act(async () => props(button('Scan')).onClick());
  await act(async () => props(box()).onChange({ target: { value: code } }));
  await act(async () => props(box()).onKeyDown({ key: 'Enter', preventDefault() {} }));
};

beforeEach(async () => {
  dom = installMiniDom();
  added = [];
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { DocItemGrid } = await import('./DocParts');
  root = createRoot(dom.container);
  await act(async () => root.render(<DocItemGrid lines={[]} products={PRODUCTS} onAdd={(p) => added.push(p.id)} />));
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); });

describe('scanning on a new document', () => {
  it('one product on the code: added, and the list closes', async () => {
    await scan('7702');
    expect(added).toEqual(['t']);
    expect(box()).toBeUndefined();
  });

  it('two on the code: neither is added, both are listed, and the one clicked is', async () => {
    await scan('8901');
    expect(added).toEqual([]);
    expect(dom.container.textContent).toContain('2 products have this code. Choose one.');
    expect(dom.container.textContent).not.toContain('Towel');
    await act(async () => props(button('Soap 55')).onClick());
    expect(added).toEqual(['s55']);
  });
});
