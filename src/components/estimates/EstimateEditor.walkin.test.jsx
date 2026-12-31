import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

vi.mock('../../lib/supabase', () => ({ supabase: { from: () => ({ select: () => ({ eq: () => ({ is: async () => ({ data: [] }) }) }) }) } }));
globalThis.React = React;
const { default: EstimateEditor } = await import('./EstimateEditor.jsx');

let dom; let root; let act;
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const clientSelect = () => walk(dom.container, (n) => n.nodeName === 'SELECT')[0];
const options = () => walk(clientSelect(), (n) => n.nodeName === 'OPTION');
const choose = async (label) => {
  const o = options().find((x) => x.textContent === label);
  await act(async () => { props(clientSelect()).onChange({ target: { value: props(o).value } }); });
};
const update = async () => {
  const b = walk(dom.container, (n) => n.nodeName === 'BUTTON' && n.textContent === 'Update estimate')[0];
  await act(async () => { await props(b).onClick(); });
};

const TYPED = {
  id: 'e1', client_id: null, client_name: 'Asha Stores', client_gstin: '32ABCDE1234F1Z5', client_phone: '9000000000',
  client_address: 'Market Road', place_of_supply: 'Karnataka', items: [{ name: 'Rice', qty: 1, rate: 100, taxRate: 0 }],
  taxable_amount: 100, tax_total: 0, round_off: 0, discount_total: 0, grand_total: 100,
};
const CLIENTS = [{ id: 'c1', name: 'Bala', state: 'Kerala' }];
let onSave;
const mount = async () => {
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  await act(async () => {
    root.render(<EstimateEditor estimate={TYPED} clients={CLIENTS} businessProfile={{ state: 'Kerala', tax_mode: 'EXCLUSIVE' }} onSave={onSave} onClose={() => {}} />);
  });
};
beforeEach(async () => {
  dom = installMiniDom();
  // react-dom reads select.options, which miniDom does not have.
  Object.defineProperty(Object.getPrototypeOf(dom.container), 'options', {
    configurable: true,
    get() { const out = []; const down = (n) => { for (const c of n.childNodes) { if (c.nodeName === 'OPTION') out.push(c); down(c); } }; down(this); return out; },
  });
  ({ act } = await import('react'));
  onSave = vi.fn(async () => ({ error: null }));
});
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); });

const WALK_IN = { client_id: null, client_name: 'Walk-in', client_gstin: null, client_phone: null, client_address: null, place_of_supply: null };
const KEPT = 'Asha Stores (not in your clients)';

describe('an estimate saved with a typed customer name', () => {
  it('can be set to Walk-in: the typed details are cleared', async () => {
    await mount();
    await choose('Walk-in (no client)');
    await update();
    expect(onSave.mock.calls[0][1]).toMatchObject({ ...WALK_IN, is_interstate: false });
  });
  it('left alone, it keeps the typed customer', async () => {
    await mount();
    await update();
    expect(onSave.mock.calls[0][1]).toMatchObject({ client_name: 'Asha Stores', client_gstin: '32ABCDE1234F1Z5', place_of_supply: 'Karnataka' });
    expect(onSave.mock.calls[0][1]).not.toHaveProperty('client_address');
  });
  it('after picking a client, both Walk-in and the typed name can still be chosen', async () => {
    await mount();
    await choose('Bala');
    await choose(KEPT);
    await update();
    expect(onSave.mock.calls[0][1]).toMatchObject({ client_id: null, client_name: 'Asha Stores' });
    await choose('Bala');
    await choose('Walk-in (no client)');
    await update();
    expect(onSave.mock.calls[1][1]).toMatchObject(WALK_IN);
  });
});
