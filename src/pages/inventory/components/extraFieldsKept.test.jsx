import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';
import { updateProductRow } from '../../../lib/productUpdate';

/**
 * The extra fields of an item (products.attributes) on the real Add / Edit
 * form: what a pack that is switched off stored stays stored, whichever way
 * the save goes out. Made-up items only.
 */
let packOn;
vi.mock('../../../lib/supabase', () => ({ supabase: {}, uploadProductImage: async () => ({}), listTenantProductImages: async () => [] }));
vi.mock('../../../context/TenantContext', () => ({ useTenant: () => ({ businessType: 'RETAIL', isModuleOn: (k) => packOn && k === 'automotive' }) }));
vi.mock('../../../lib/catalogLookup', async (original) => ({ ...(await original()), lookupIsLive: () => false }));

const STORED = { part_no: 'MF-220', warranty_months: 12, shelf_tag: 'kept by a newer version' };
const item = (attributes) => ({ id: 'p1', name: 'Oil filter', sku: 'OF', category: 'Parts', unit: 'PCS', sellingPrice: 100, costPrice: 60, taxRate: 0, tags: [], ...(attributes === undefined ? {} : { attributes }) });

let dom; let root; let act; let saved;
beforeEach(async () => {
  dom = installMiniDom();
  globalThis.React = React;
  ({ act } = await import('react'));
  saved = []; answers = []; packOn = true;
});
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); });

const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.document.body, pred)[0];
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const input = (label) => {
  const l = find((n) => n.nodeName === 'LABEL' && n.textContent.startsWith(label));
  return find((n) => n.nodeName === 'INPUT' && n.getAttribute('id') === (l.getAttribute('for') ?? l.getAttribute('htmlFor')));
};
const type = (label, value) => act(async () => { props(input(label)).onChange({ target: { value } }); });

// What the next saves answer, in order; {} once they run out.
let answers;
async function open(editingProduct) {
  const { default: AddItemModal } = await import('./AddItemModal');
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  const onSave = async (row) => { saved.push(row); const a = answers.shift() || {}; if (a.throws) throw a.throws; return a; };
  const show = async (isOpen) => act(async () => {
    root.render(<AddItemModal isOpen={isOpen} onClose={() => {}} onSave={onSave} editingProduct={editingProduct}
      tenantId="t1" productCategories={[{ name: 'Parts' }]} existingBarcodes={new Set()} onSeeBarcode={() => {}} />);
  });
  await show(true);
  return show;
}
const press = () => act(async () => { await props(find((n) => n.nodeName === 'FORM')).onSubmit({ preventDefault() {} }); });
const save = async () => {
  await act(async () => { await props(find((n) => n.nodeName === 'FORM')).onSubmit({ preventDefault() {} }); });
  expect(saved, dom.document.body.textContent).toHaveLength(1);
  return saved[0];
};
// What the row holds afterwards: a column the save does not send is untouched.
const after = (stored, row) => ('attributes' in row ? row.attributes : stored);

describe('editing an item', () => {
  it('pack off: every stored field stays, on the web, the desktop queue and the web offline queue', async () => {
    packOn = false;
    await open(item(STORED));
    const row = await save();
    expect(after(STORED, row)).toEqual(STORED);

    const sent = [];
    const deps = {
      tenantId: 't1', isElectron: () => false, isOfflineError: () => true, refetch: async () => {}, applyLocal: (_id, r) => sent.push(r),
      upsertCachedRow: async (_t, r) => { sent.push(r); }, restUpdate: async (_t, r) => { sent.push(r); return { error: null }; },
      queueFirst: async ({ payload }) => { sent.push(payload); return { queued: true }; },
      queueAfterTransportFailure: async ({ payload }) => { sent.push(payload); return true; },
    };
    await updateProductRow(deps, 'p1', row);
    await updateProductRow({ ...deps, isElectron: () => true }, 'p1', row);
    await updateProductRow({ ...deps, restUpdate: async () => ({ error: new Error('Failed to fetch') }) }, 'p1', row);
    expect(sent).toHaveLength(7);
    for (const r of sent) expect(after(STORED, r)).toEqual(STORED);
  });

  it('pack on: its field saves, and a field no pack here knows stays', async () => {
    await open(item(STORED));
    await type('Part number', 'MF-999');
    expect(after(STORED, await save())).toEqual({ ...STORED, part_no: 'MF-999' });
  });

  it('pack on: a cleared field is cleared, the rest stays', async () => {
    await open(item(STORED));
    await type('Part number', '');
    expect(after(STORED, await save())).toEqual({ warranty_months: 12, shelf_tag: STORED.shelf_tag });
  });

  it('pack on, extra fields not touched: the column is not sent at all', async () => {
    await open(item(STORED));
    await type('Name', 'Oil filter, new');
    expect(await save()).not.toHaveProperty('attributes');
  });

  it('a copy of the item without the column (null or missing) never empties it', async () => {
    for (const a of [null, undefined]) {
      saved = [];
      await open(item(a));
      expect(await save()).not.toHaveProperty('attributes');
      await act(async () => root.unmount());
    }
  });
});

describe('after a save was tried in this form', () => {
  const lost = { throws: new TypeError('Failed to fetch') };
  const refused = { error: { message: 'duplicate key value', code: '23505' } };

  it('an unconfirmed save, then the old value typed back: the old value is sent', async () => {
    answers = [lost];
    await open(item(STORED));
    await type('Part number', 'MF-999');
    await press();
    await type('Part number', STORED.part_no);
    await press();
    expect(saved).toHaveLength(2);
    expect(saved[1].attributes).toEqual(STORED);
  });

  it('a field that was empty, filled, not confirmed, then emptied again: it is cleared', async () => {
    answers = [lost];
    await open(item({}));
    await type('Part number', 'MF-999');
    await press();
    await type('Part number', '');
    await press();
    expect(saved[1].attributes).toEqual({});
  });

  it('a refused save that did not carry the column: the retry still does not send it', async () => {
    answers = [refused];
    await open(item(STORED));
    await type('Name', 'Oil filter, new');
    await press();
    await press();
    // Another device may have changed the part number since: leave it alone.
    expect(saved[0]).not.toHaveProperty('attributes');
    expect(saved[1]).not.toHaveProperty('attributes');
  });

  it('a refused save that carried the column, then the old value: it is sent', async () => {
    answers = [refused];
    await open(item(STORED));
    await type('Part number', 'MF-999');
    await press();
    await type('Part number', STORED.part_no);
    await press();
    expect(saved[1].attributes).toEqual(STORED);
  });

  it('closed and opened again: starts fresh', async () => {
    answers = [lost];
    const show = await open(item(STORED));
    await type('Part number', 'MF-999');
    await press();
    await show(false);
    await show(true);
    await press();
    expect(saved[0]).toHaveProperty('attributes');
    expect(saved[1]).not.toHaveProperty('attributes');
  });

  it('pack off: never sent, however often it is tried', async () => {
    packOn = false;
    answers = [refused];
    await open(item(STORED));
    await press();
    await press();
    expect(saved[1]).not.toHaveProperty('attributes');
  });
});

describe('adding an item', () => {
  const add = async () => {
    await open(null);
    await type('Name', 'Oil filter');
    await act(async () => {
      for (const id of ['it-cost', 'it-sell']) props(find((n) => n.getAttribute?.('id') === id)).onChange({ target: { value: '50' } });
    });
  };
  it('pack on: what was typed is saved, blanks are not', async () => {
    await add();
    await type('Part number', ' MF-1 ');
    expect((await save()).attributes).toEqual({ part_no: 'MF-1' });
  });
  it('pack off: nothing extra', async () => {
    packOn = false;
    await add();
    expect((await save()).attributes).toEqual({});
  });
});
