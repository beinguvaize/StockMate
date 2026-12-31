import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';
import { ean13CheckDigit } from '../../../lib/labelPrint';

/** Two products on one barcode: the real register asks which, and never picks. */
const seen = vi.hoisted(() => ({ notes: [], camera: false, onCode: null, onClose: null, scanOpen: false }));
vi.mock('../../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }) }));
vi.mock('../../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (m) => seen.notes.push(m) }) }));
vi.mock('../../../context/AuthContext', () => ({ useAuth: () => ({ isOwner: true }) }));
vi.mock('../../../context/OfflineContext', () => ({ useOffline: () => ({ online: true }) }));
vi.mock('../../../lib/supabase', () => {
  const chain = () => new Proxy(() => {}, {
    get: (_t, k) => (k === 'then' ? (res) => res({ data: [], error: null }) : chain()), apply: () => chain(),
  });
  return { supabase: chain() };
});
vi.mock('../../../lib/errorLogger', () => ({ logCodedError: async () => {} }));
vi.mock('../../../hooks/useFillHeight', () => ({ useFillHeight: () => [{ current: null }, null] }));
vi.mock('../../../lib/pos/cameraScan', () => ({ cameraScanSupported: () => true }));
vi.mock('../../../components/pos/ScanSheet', () => ({ default: ({ open, onCode, onClose }) => { seen.scanOpen = open; seen.onClose = onClose; seen.onCode = onCode; return null; } }));
vi.mock('./CashBillPrint', () => ({ default: () => null }));
globalThis.React = React;
globalThis.CSS ??= { escape: String };

const product = (id, name, barcode, sellingPrice, over = {}) => ({ id, name, barcode, sellingPrice, stock: 100, unit: 'PCS', category: 'Bath', taxRate: 0, ...over });
const SOAPS = [product('s40', 'Soap 40', '8901', 40), product('s55', 'Soap 55', '8901', 55), product('t', 'Towel', '7702', 90, { category: 'Linen' })];

let dom; let root; let act; let saved;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c) || {})) out.push(c); all(c, test, out); } } return out; };
const box = () => all(dom.container, (p) => 'data-pos-search' in p)[0];
const rows = () => all(dom.container, (p) => p.role === 'option').map((r) => ({ name: SOAPS.concat(WEIGHED).find((p) => r.textContent.includes(p.name))?.name, click: () => props(r).onClick() }));
const run = (f) => act(async () => { await f(); await new Promise((r) => setTimeout(r, 2)); });
const type = (value) => run(() => props(box()).onChange({ target: { value } }));
const enter = () => run(() => props(box()).onKeyDown({ key: 'Enter', preventDefault() {} }));
const scan = async (code) => { await type(code); await enter(); };
const WEIGHED = [product('tom', 'Tomato', '', 50, { sku: '12345', unit: 'KG' }), product('oni', 'Onion', '', 40, { sku: '12345', unit: 'KG' })];

async function open(products, over = {}) {
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { default: InvoiceBuilder } = await import('./InvoiceBuilder.jsx');
  saved = [];
  root = createRoot(dom.container);
  await run(() => root.render(<InvoiceBuilder products={products} clients={[]} currentTenantId="t" taxMode="NONE" {...over}
    onPlaceSale={async (s) => { saved.push(s); return { success: true }; }} />));
}
/** Saves the bill and says what was on it. */
async function bill() {
  const key = (k) => run(() => window.dispatchEvent({ type: 'keydown', key: k, code: k, preventDefault() {}, defaultPrevented: false }));
  await key('F10');
  document.activeElement = null; // a real browser lets go of the search box when it leaves the page
  await key('Enter');
  for (let i = 0; i < 200 && !saved.length; i += 1) await run(() => {});
  return (saved[0]?.items || []).map((i) => [i.name, Number(i.quantity)]);
}
beforeEach(() => { seen.notes = []; });
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); });

describe('a code two products carry', () => {
  it('a scan adds neither, lists both and says so; the one clicked is added', async () => {
    await open(SOAPS);
    await scan('8901');
    expect(rows().map((r) => r.name)).toEqual(['Soap 40', 'Soap 55']);
    expect(seen.notes).toEqual(['2 products have this code. Choose one.']);
    await run(() => rows()[1].click());
    expect(props(box()).value).toBe(''); // ready for the next scan
    expect(await bill()).toEqual([['Soap 55', 1]]);
  });

  it('lists them whatever category is chosen, and in every form of the code', async () => {
    await open([product('a', 'Soap 40', '012345678905', 40), product('b', 'Soap 55', '12345678905', 55), SOAPS[2]]);
    const linen = all(dom.container, (p) => 'aria-pressed' in p).find((b) => b.textContent === 'Linen');
    await run(() => props(linen).onClick());
    await scan('0012345678905');
    expect(rows().map((r) => r.name)).toEqual(['Soap 40', 'Soap 55']);
  });

  it('the camera closes so that the list can be used', async () => {
    await open(SOAPS);
    await run(() => props(all(dom.container, (p) => /camera/i.test(p['aria-label'] || ''))[0]).onClick());
    expect(seen.scanOpen).toBe(true);
    await run(() => seen.onCode('8901'));
    expect(seen.scanOpen).toBe(false);
    expect(rows().map((r) => r.name)).toEqual(['Soap 40', 'Soap 55']);
  });

  it('a weighed label keeps its weight for the item chosen', async () => {
    await open(WEIGHED, { scaleOn: true });
    await scan(`211234500380${ean13CheckDigit('211234500380')}`);
    expect(seen.notes).toEqual(['2 products have this code. Choose one.']);
    await run(() => rows().find((r) => r.name === 'Onion').click());
    expect(await bill()).toEqual([['Onion', 0.38]]);
  });

  it('an unknown code from the camera adds nothing and says so, even with one product in the list', async () => {
    const camera = () => run(() => props(all(dom.container, (p) => /camera/i.test(p['aria-label'] || ''))[0]).onClick());
    await open(SOAPS);
    const linen = all(dom.container, (p) => 'aria-pressed' in p).find((b) => b.textContent === 'Linen');
    await run(() => props(linen).onClick());
    expect(rows().map((r) => r.name)).toEqual(['Towel']);
    await camera();
    await run(() => seen.onCode('999999'));
    expect(seen.notes).toEqual(['No product with code 999999']);
    expect(seen.scanOpen).toBe(true); // ready for the next one
    await run(() => seen.onCode('8901234')); // part of nothing, though a barcode begins like it
    await run(() => seen.onCode('770')); // part of the towel's barcode
    expect(seen.notes).toHaveLength(3);
    await run(() => seen.onCode('7702'));
    await run(() => seen.onClose());
    expect(await bill()).toEqual([['Towel', 1]]);
  });

  it('typing part of a name and Enter still adds the only match', async () => {
    await open(SOAPS);
    await scan('towe');
    expect(await bill()).toEqual([['Towel', 1]]);
  });

  it('a code of one product is added at once, as before', async () => {
    await open(SOAPS);
    await scan('7702');
    expect(seen.notes).toEqual([]);
    expect(await bill()).toEqual([['Towel', 1]]);
  });
});
