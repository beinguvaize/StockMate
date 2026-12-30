import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';

/**
 * Barcode fill on the real Add Product form (approved barcode-fill board).
 * The lookup is a stand-in that answers when the test says so. Made-up codes.
 */
const A = '8900000000012';
const B = '8900000000029';
const GHEE = { display_name: 'Milma Ghee 200 ml', name: 'Ghee', brand: 'Milma', pack_size: '200 ml', category_label: 'Dairy', source_label: 'Open Food Facts' };
const SOAP = { display_name: 'Test Soap 75 g', name: 'Soap', brand: 'Test', pack_size: '75 g', category_label: 'Soap & Cleaning', source_label: 'Open Beauty Facts' };

let asked; let live;
vi.mock('../../../lib/catalogLookup', async (original) => ({
  ...(await original()),
  lookupIsLive: () => live,
  lookupBarcode: (code, { signal }) => new Promise((resolve) => { asked.push({ code, signal, reply: resolve }); }),
}));
vi.mock('../../../lib/supabase', () => ({ supabase: {}, uploadProductImage: async () => ({}), listTenantProductImages: async () => [] }));
vi.mock('../../../context/TenantContext', () => ({ useTenant: () => ({ businessType: 'RETAIL', isModuleOn: () => false }) }));

let dom; let root; let act; let saved; let seen;
beforeEach(async () => {
  vi.useFakeTimers();
  dom = installMiniDom();
  globalThis.React = React;
  const make = dom.document.createElement.bind(dom.document);
  dom.document.createElement = (tag) => {
    const el = make(tag);
    if (String(tag).toLowerCase() === 'select') Object.defineProperty(el, 'options', { get() { return el.childNodes.filter((c) => c.nodeName === 'OPTION'); } });
    return el;
  };
  ({ act } = await import('react'));
  asked = []; live = true; saved = []; seen = [];
  Object.defineProperty(globalThis.navigator, 'onLine', { value: true, configurable: true });
});
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); vi.useRealTimers(); });

const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.document.body, pred)[0];
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const box = (id) => find((n) => n.nodeType === 1 && n.getAttribute('id') === id);
const val = (id) => props(box(id)).value;
const text = () => dom.document.body.textContent;
const status = () => find((n) => n.nodeType === 1 && n.getAttribute('role') === 'status').textContent;
const button = (t) => find((n) => n.nodeName === 'BUTTON' && n.textContent.trim() === t);
const press = (t) => act(async () => { await props(button(t)).onClick(); });
const type = (id, value) => act(async () => { props(box(id)).onChange({ target: { value } }); });
const pause = (ms = 700) => act(async () => { await vi.advanceTimersByTimeAsync(ms); });
const answer = (reply, i = asked.length - 1) => act(async () => { asked[i].reply(reply); });
const enter = async (over = {}) => {
  const e = { key: 'Enter', preventDefault: vi.fn(), target: { value: val('it-barcode'), select: vi.fn() }, ...over };
  await act(async () => { props(box('it-barcode')).onKeyDown(e); });
  return e;
};
const blur = () => act(async () => { props(box('it-barcode')).onBlur({ target: { value: val('it-barcode') } }); });
const scan = async (code) => { await type('it-barcode', code); return enter(); };

async function open(over = {}) {
  const { default: AddItemModal } = await import('./AddItemModal');
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  const form = (more) => (
    <AddItemModal isOpen onClose={() => {}} onSave={async (row) => { saved.push(row); return {}; }} editingProduct={null} tenantId="t1"
      productCategories={[{ name: 'Grocery' }, { name: 'dairy' }]} existingBarcodes={new Set([B])} onSeeBarcode={(c) => seen.push(c)} {...over} {...more} />
  );
  await act(async () => { root.render(form()); });
  return { again: (more) => act(async () => { root.render(form(more)); }) };
}

describe('when it looks up', () => {
  it('the scanner\'s Enter looks up at once and never submits the form', async () => {
    await open();
    const e = await scan(A);
    expect(e.preventDefault).toHaveBeenCalledTimes(1);
    expect(asked.map((a) => a.code)).toEqual([A]);
    expect(status()).toBe('Looking up…');
    // the second Enter some scanners send, the pause and leaving the box ask nothing more
    expect((await enter()).preventDefault).toHaveBeenCalled();
    await pause(); await blur();
    expect(asked).toHaveLength(1);
    expect(saved).toEqual([]);
  });
  it('Enter is held whatever is in the box, on Edit too', async () => {
    await open();
    for (const v of ['', '89', 'SHELF-1', B]) { await type('it-barcode', v); expect((await enter()).preventDefault).toHaveBeenCalled(); }
    await act(async () => root.unmount());
    await open({ editingProduct: { id: 'p1', name: 'Old', sku: 'S', category: 'X', barcode: A } });
    expect((await enter()).preventDefault).toHaveBeenCalled();
    expect(asked).toEqual([]);
  });
  it('Enter selects the box, so a second scan replaces the first: Add, Edit and an Assign code', async () => {
    await open();
    expect((await scan(A)).target.select).toHaveBeenCalledTimes(1);
    await act(async () => { props(find((n) => n.nodeName === 'BUTTON' && n.getAttribute('title') === 'Auto-generate an EAN-13 barcode')).onClick(); });
    const own = val('it-barcode');
    expect((await enter()).target.select).toHaveBeenCalledTimes(1);
    expect(val('it-barcode')).toBe(own);
    expect(asked).toHaveLength(1);
    expect((await enter({ ctrlKey: true })).target.select).not.toHaveBeenCalled();
    await act(async () => root.unmount());
    await open({ editingProduct: { id: 'p1', name: 'Old', sku: 'S', category: 'X', barcode: A } });
    expect((await enter()).target.select).toHaveBeenCalledTimes(1);
    expect([val('it-barcode'), val('it-name')]).toEqual([A, 'Old']);
    expect(asked).toHaveLength(1);
  });
  it('Ctrl Enter is left for the form\'s own save key', async () => {
    await open();
    await type('it-barcode', A);
    expect((await enter({ ctrlKey: true })).preventDefault).not.toHaveBeenCalled();
    expect((await enter({ metaKey: true })).preventDefault).not.toHaveBeenCalled();
    expect(asked).toEqual([]);
  });
  it('700 ms after typing stops, or on leaving the box; only a full valid code', async () => {
    await open();
    for (const v of ['89', '890000', A.slice(0, 12), A]) { await type('it-barcode', v); await pause(300); }
    expect(asked).toEqual([]);
    await pause(400);
    expect(asked.map((a) => a.code)).toEqual([A]);
    await type('it-barcode', '8900000000013'); await blur(); await pause();
    expect(asked).toHaveLength(1);
    expect(status()).toBe('');
    await type('it-barcode', '012345678905'); await blur();
    expect(asked[1].code).toBe('0012345678905');
  });
  it('never on Edit Product, never for a service, never for a code we made', async () => {
    await open({ editingProduct: { id: 'p1', name: 'Old', sku: 'S', category: 'X', barcode: '' } });
    await scan(A); await blur(); await pause();
    await act(async () => root.unmount());
    await open();
    await act(async () => { props(box('it-type')).onChange({ target: { value: 'SERVICE' } }); });
    await scan(A); await blur(); await pause();
    await act(async () => { props(box('it-type')).onChange({ target: { value: 'STANDARD' } }); });
    await act(async () => { props(find((n) => n.nodeName === 'BUTTON' && n.getAttribute('title') === 'Auto-generate an EAN-13 barcode')).onClick(); });
    expect(val('it-barcode')).toMatch(/^29\d{11}$/);
    await blur(); await enter(); await pause();
    expect(asked).toEqual([]);
  });
  it('a barcode already on a product: said, not looked up, and See it', async () => {
    await open();
    await scan(B);
    expect(status()).toBe('You already have a product with this barcode See it');
    expect(asked).toEqual([]);
    await press('See it');
    expect(seen).toEqual([B]);
  });
  it('the question over the form: Keep typing has the focus, Ctrl Enter saves nothing, Esc goes back to See it', async () => {
    const submit = vi.fn(); const closed = vi.fn();
    const key = (over) => act(async () => { dom.document.dispatchEvent({ type: 'keydown', preventDefault() {}, stopPropagation() {}, ...over }); });
    await open({ onClose: closed });
    find((n) => n.nodeName === 'FORM').requestSubmit = submit;
    await type('it-name', 'Mine');
    await scan(B);
    button('See it').focus();
    await press('See it');
    expect(dom.document.activeElement).toBe(button('Keep typing'));
    for (const k of ['ctrlKey', 'metaKey']) await key({ key: 'Enter', [k]: true });
    expect(submit).not.toHaveBeenCalled();
    await key({ key: 'Escape' });
    expect(button('Keep typing')).toBeUndefined();
    expect(closed).not.toHaveBeenCalled();
    expect(dom.document.activeElement).toBe(button('See it'));
    await key({ key: 'Enter', ctrlKey: true });
    expect(submit).toHaveBeenCalledTimes(1);
  });
  it('See it asks first when something was typed, and keeps it', async () => {
    await open();
    await type('it-sell', '40');
    await scan(B);
    await press('See it');
    expect(seen).toEqual([]);
    expect(text()).toContain('What you typed here is not saved and will be lost.');
    await press('Keep typing');
    expect(text()).not.toContain('will be lost');
    expect([val('it-sell'), val('it-barcode')]).toEqual(['40', B]);
    await press('See it'); await press('See the other product');
    expect(seen).toEqual([B]);
  });
  it('no internet: said at once, no call; Enter tries again', async () => {
    await open();
    Object.defineProperty(globalThis.navigator, 'onLine', { value: false, configurable: true });
    await scan(A);
    expect(status()).toBe('No internet. Type the details.');
    expect(asked).toEqual([]);
    Object.defineProperty(globalThis.navigator, 'onLine', { value: true, configurable: true });
    await enter();
    expect(asked).toHaveLength(1);
  });
});

describe('what it fills', () => {
  it('name and category, marked; price, cost, GST, HSN and SKU untouched', async () => {
    await open();
    const ids = ['it-cost', 'it-sell', 'it-sku', 'it-hsn', 'it-slab', 'it-unit', 'it-conv'];
    const before = ids.map(val);
    await scan(A); await answer({ kind: 'found', item: GHEE });
    expect([val('it-name'), val('it-cat')]).toEqual(['Milma Ghee 200 ml', 'dairy']);
    expect(ids.map(val)).toEqual(before);
    expect(status()).toBe('Found');
    expect(text()).toContain('Brand: Milma · Size: 200 ml · Category: dairy');
    expect(text()).toContain('From Open Food Facts. Check before you save.');
    expect(text().match(/Filled for you/g)).toHaveLength(2);
    expect(saved).toEqual([]);
    await type('it-name', 'Milma Ghee jar');
    expect(text().match(/Filled for you/g)).toHaveLength(1);
  });
  it('a name typed before, or while waiting, stays; ours waits with Use; Undo gives his back', async () => {
    await open();
    await scan(A);
    await type('it-name', 'Milma Nei 200');
    await answer({ kind: 'found', item: GHEE });
    expect(val('it-name')).toBe('Milma Nei 200');
    expect(val('it-cat')).toBe('dairy');
    expect(text()).toContain('You typed this, so we kept it. We found: Milma Ghee 200 ml');
    await press('Use');
    expect(val('it-name')).toBe('Milma Ghee 200 ml');
    expect(text()).not.toContain('You typed this');
    await press('Undo');
    expect([val('it-name'), val('it-cat')]).toEqual(['Milma Nei 200', '']);
    expect(status()).toBe('');
    await blur();
    expect(asked).toHaveLength(1);
  });
  it('a category typed before, or while waiting, stays; Undo leaves it too', async () => {
    await open();
    await type('it-cat', 'Grocery');
    await scan(A); await answer({ kind: 'found', item: GHEE });
    expect([val('it-name'), val('it-cat')]).toEqual(['Milma Ghee 200 ml', 'Grocery']);
    await press('Undo');
    expect([val('it-name'), val('it-cat')]).toEqual(['', 'Grocery']);
    await scan(B); await type('it-cat', 'Oils'); await answer({ kind: 'found', item: GHEE });
    expect(val('it-cat')).toBe('Oils');
  });
  it('Enter twice on the same barcode: still ours, asked once, and Undo clears it', async () => {
    await open();
    await scan(A); await answer({ kind: 'found', item: GHEE });
    await scan(A); await enter(); await blur(); await pause();
    expect(asked).toHaveLength(1);
    expect(text().split('Filled for you')).toHaveLength(3);
    await press('Undo');
    expect([val('it-name'), val('it-cat')]).toEqual(['', '']);
  });
  it.each(['none', 'fail'])('Enter twice, then another barcode (%s): nothing of the first stays', async (kind) => {
    await open();
    await scan(A); await answer({ kind: 'found', item: GHEE });
    await enter();
    await scan(B);
    expect([val('it-name'), val('it-cat')]).toEqual(['', '']);
    await answer({ kind });
    expect([val('it-barcode'), val('it-name'), val('it-cat')]).toEqual([B, '', '']);
    expect(text()).not.toContain('Filled for you');
  });
  it('in the shop\'s text style; its own category as it wrote it', async () => {
    const { setShopTextStyleLocal } = await import('../../../lib/shopTextStyle');
    setShopTextStyleLocal('upper');
    try {
      await open({ existingBarcodes: new Set() });
      await scan(A); await answer({ kind: 'found', item: GHEE });
      expect([val('it-name'), val('it-cat')]).toEqual(['MILMA GHEE 200 ML', 'dairy']);
      await scan(B); await answer({ kind: 'found', item: SOAP });
      expect(val('it-name')).toBe('TEST SOAP 75 G');
      expect(text()).toContain('We found: SOAP & CLEANING');
    } finally { setShopTextStyleLocal('proper'); }
  });
  it('Undo leaves a field he changed since', async () => {
    await open();
    await scan(A); await answer({ kind: 'found', item: GHEE });
    await type('it-cat', 'Grocery');
    await press('Undo');
    expect([val('it-name'), val('it-cat')]).toEqual(['', 'Grocery']);
  });
  it('a category the shop does not have is offered, not filled', async () => {
    await open();
    await scan(A); await answer({ kind: 'found', item: SOAP });
    expect(val('it-cat')).toBe('');
    expect(text()).toContain('We found: Soap & Cleaning');
    expect(text()).toContain('From Open Beauty Facts.');
    await press('Use');
    expect(val('it-cat')).toBe('Soap & Cleaning');
  });
  it('no category known: says so', async () => {
    await open();
    await scan(A); await answer({ kind: 'found', item: { ...GHEE, category_label: null } });
    expect(status()).toBe('Name found. Please pick a category.');
    expect([val('it-name'), val('it-cat')]).toEqual(['Milma Ghee 200 ml', '']);
  });
  it.each([['none', 'No details found. Please type them.'], ['fail', 'Could not look this up now. Type the details.'], ['silent', '']])('%s: "%s", nothing filled', async (kind, words) => {
    await open();
    await scan(A); await answer({ kind });
    expect(status()).toBe(words);
    expect([val('it-name'), val('it-cat')]).toEqual(['', '']);
  });
});

describe('late replies and another barcode', () => {
  it('a reply for the barcode before is dropped', async () => {
    await open({ existingBarcodes: new Set() });
    await scan(A); await scan(B);
    expect(asked[0].signal.aborted).toBe(true);
    await answer({ kind: 'found', item: GHEE }, 0);
    expect(val('it-name')).toBe('');
    expect(status()).toBe('Looking up…');
    await answer({ kind: 'found', item: SOAP }, 1);
    expect(val('it-name')).toBe('Test Soap 75 g');
  });
  it('another barcode takes back what we filled and he did not touch', async () => {
    await open({ existingBarcodes: new Set() });
    await scan(A); await answer({ kind: 'found', item: GHEE });
    await type('it-cat', 'Grocery');
    await scan(B);
    expect([val('it-name'), val('it-cat')]).toEqual(['', 'Grocery']);
    await answer({ kind: 'none' });
    expect(val('it-name')).toBe('');
  });
  it('the same code with a leading 0 or a space keeps everything', async () => {
    await open();
    await scan('012345678905'); await answer({ kind: 'found', item: GHEE });
    await type('it-barcode', '0012345678905 '); await blur(); await pause();
    expect(asked).toHaveLength(1);
    expect(val('it-name')).toBe('Milma Ghee 200 ml');
    expect(text().match(/Filled for you/g)).toHaveLength(2);
  });
  it('turned into a service after a fill: what we filled goes, what he typed stays', async () => {
    await open();
    await scan(A); await answer({ kind: 'found', item: GHEE });
    await type('it-cat', 'Grocery');
    await act(async () => { props(box('it-type')).onChange({ target: { value: 'SERVICE' } }); });
    expect([val('it-name'), val('it-cat')]).toEqual(['', 'Grocery']);
    expect(text()).not.toContain('Filled for you');
    await act(async () => { props(box('it-type')).onChange({ target: { value: 'STANDARD' } }); });
    expect([val('it-name'), status()]).toEqual(['', '']);
    await enter();
    expect(asked).toHaveLength(2);
  });
  it('closed, or turned into a service, while waiting: dropped', async () => {
    const { again } = await open();
    await scan(A);
    await act(async () => { props(box('it-type')).onChange({ target: { value: 'SERVICE' } }); });
    expect(asked[0].signal.aborted).toBe(true);
    await answer({ kind: 'found', item: GHEE });
    expect(val('it-name')).toBe('');
    await act(async () => { props(box('it-type')).onChange({ target: { value: 'STANDARD' } }); });
    expect(status()).toBe('');
    await enter();
    expect(asked).toHaveLength(2);
    await again({ isOpen: false });
    expect(asked[1].signal.aborted).toBe(true);
  });
});

describe('a save is running', () => {
  const submit = () => act(async () => { props(find((n) => n.nodeName === 'FORM')).onSubmit({ preventDefault() {} }); });
  it('a late reply is dropped: nothing shows as filled that is not in the saved row', async () => {
    let done;
    await open({ onSave: (row) => { saved.push(row); return new Promise((ok) => { done = ok; }); } });
    await type('it-name', 'Mine'); await type('it-cost', '10'); await type('it-sell', '12');
    await scan(A);
    expect(status()).toBe('Looking up…');
    await submit();
    expect(saved).toHaveLength(1);
    expect(asked[0].signal.aborted).toBe(true);
    await answer({ kind: 'found', item: GHEE });
    expect(val('it-cat')).toBe(saved[0].category);
    expect(val('it-cat')).toBe('');
    expect(text()).not.toContain('Filled for you');
    expect(status()).toBe('');
    // nor does a pause in typing or leaving the box ask while it runs
    await blur(); await pause();
    expect(asked).toHaveLength(1);
    // refused: a scan looks up again
    await act(async () => { done({ error: { message: 'no' } }); });
    await enter();
    expect(asked).toHaveLength(2);
  });
  it('a reply just before Save is in the saved row', async () => {
    await open();
    await type('it-cost', '10'); await type('it-sell', '12');
    await scan(A); await answer({ kind: 'found', item: GHEE });
    await submit();
    expect(saved[0]).toMatchObject({ name: 'Milma Ghee 200 ml', category: 'dairy', barcode: A });
  });
});

describe('before the server is live', () => {
  it('nothing about lookups shows: not the hint, not "Looking up", not "no internet"', async () => {
    live = false;
    await open();
    expect(text()).toContain('Scan or type. Assign never repeats a code already in use');
    expect(text()).not.toContain('Scan or type first');
    await scan(A);
    expect(status()).toBe('');
    await answer({ kind: 'silent' });
    expect(status()).toBe('');
    Object.defineProperty(globalThis.navigator, 'onLine', { value: false, configurable: true });
    await scan('012345678905');
    expect(status()).toBe('');
  });
  it('once live, the hint says what a scan does', async () => {
    await open();
    expect(text()).toContain('Scan or type first. The name and category fill if we find them');
    expect(props(box('it-barcode')).autoFocus).toBe(true);
  });
});
