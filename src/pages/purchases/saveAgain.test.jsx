import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';

/** A bill is saved line by line. Save pressed again books no line twice. */
globalThis.React = React;
const server = vi.hoisted(() => ({ rows: null, refuse: null, lose: null, unread: false, calls: null, prices: null, dated: null }));

vi.mock('../../lib/supabase', () => ({
  supabase: {
    from: () => ({
      select: () => ({ eq: (_c, id) => ({ maybeSingle: async () => (server.unread
        ? { data: null, error: { message: 'down' } } : { data: server.rows.has(id) ? { id } : null, error: null }) }) }),
      update: (v) => ({ eq: (_c, id) => ({ eq: async () => { server.dated.push([id, v.expiry_date]); return { error: null, count: 1 }; } }) }),
    }),
  },
}));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: server.business }) }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {} }) }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
const INWARD = { data: null, loading: false, refetch() {} };
vi.mock('../../components/reports/useGstr3bOutward', () => ({ useGstr3bInward: () => INWARD }));
vi.mock('../../lib/rustcore/purchaseShadow', () => ({ shadowPurchase() {} }));
const PRODUCTS = [
  { id: 'rice', name: 'Rice', unit: 'KG', stock: 1 }, { id: 'oil', name: 'Oil', unit: 'L', stock: 1 }, { id: 'salt', name: 'Salt', unit: 'KG', stock: 1 },
];
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: PRODUCTS, inventoryLocations: [], loading: false, setSellingPrice: async (...a) => { server.prices.push(a); return {}; } }) }));
const LISTS = { purchases: [], purchaseReturns: [], supplierPayments: [], suppliers: [{ id: 'sup', name: 'Supplier' }] };
vi.mock('../../hooks/usePurchases', () => ({ usePurchases: () => ({
  ...LISTS, loading: false,
  taxColumns: server.gst, billGst: server.gst, refetch() {}, setSupplierGstin: async () => ({}),
  // process_purchase: the id is the row's primary key.
  add: async (p) => {
    server.calls.push(p);
    if (server.refuse?.(p)) return { error: { code: 'P0001', message: server.refuse(p) } };
    if (server.rows.has(p.id)) return { error: { code: '23505', message: 'duplicate key value violates unique constraint "purchases_pkey"' } };
    const lost = server.lose?.(p);
    if (lost !== 'before') server.rows.set(p.id, p);
    return lost ? { error: { message: 'Failed to fetch' } } : { success: true };
  },
}) }));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c) || {}, c)) out.push(c); all(c, test, out); } } return out; };
let dom; let root;
const find = (test) => all(dom.container, test);
const text = () => dom.container.textContent;
const wait = () => act(async () => { await new Promise((r) => { setTimeout(r, 15); }); });
const set = (label, value, i = 0) => act(async () => props(find((p) => p['aria-label'] === label || p.id === label)[i]).onChange({ target: { value } }));
const save = async () => { await act(async () => { await props(find((p) => p.onSubmit)[0]).onSubmit({ preventDefault() {} }); }); await wait(); };
const removeLine = (i) => act(async () => props(find((p) => p['aria-label'] === 'Remove this line')[i]).onClick());
const button = (word) => find((p, el) => el.nodeName === 'BUTTON' && el.textContent.includes(word))[0];
const code = async (id, i) => {
  await act(async () => props(find((p) => p['aria-label'] === 'Barcode')[i]).onChange({ target: { value: id } }));
  await act(async () => props(find((p) => p['aria-label'] === 'Barcode')[i]).onKeyDown({ key: 'Enter', preventDefault() {} }));
};
/** [product, total] for each line, quantity 1. */
const fill = async (lines) => {
  await set('pf-supplier', 'sup');
  for (const [i, [id, total]] of lines.entries()) {
    if (i) await act(async () => props(button('Add another product')).onClick());
    await code(id, i); await set('Quantity', '1', i); await set('Line total', String(total), i);
  }
};
const booked = () => [...server.rows.values()].map((p) => `${p.linked_product_id} ${p.total_amount}`).sort();
const states = () => find((p) => p['data-testid'] === 'line-state').map((e) => e.textContent);
const open = async () => {
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { default: Page } = await import('./index.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={['/purchases?new=1']}><Page /></MemoryRouter>); });
  await wait();
};

beforeEach(async () => {
  for (const p of PRODUCTS) p.barcode = p.id;
  Object.assign(server, { rows: new Map(), refuse: null, lose: null, unread: false, calls: [], prices: [], dated: [], gst: false, business: {} });
  dom = installMiniDom();
  vi.stubGlobal('alert', vi.fn());
  vi.spyOn(console, 'error').mockImplementation(() => {});
  await open();
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });

const noOil = (p) => (p.linked_product_id === 'oil' && p.total_amount > 100 ? 'too much' : null);
const THREE = [['rice', 50], ['oil', 200], ['salt', 20]];

describe('one line of a bill is refused', () => {
  it('corrected and saved again: every line once', async () => {
    server.refuse = noOil;
    await fill(THREE); await save();
    expect(booked()).toEqual(['rice 50', 'salt 20']);
    expect(states()).toEqual(['Saved', 'Saved']);
    expect(alert.mock.calls[0][0]).toContain('2 item(s) of this bill are saved');
    await set('Line total', '90', 1); await save();
    expect(booked()).toEqual(['oil 90', 'rice 50', 'salt 20']);
    expect(server.calls).toHaveLength(4);
  });

  it('saved again as it is, twice: refused again, the others stay once', async () => {
    server.refuse = noOil;
    await fill(THREE); await save(); await save(); await save();
    expect(booked()).toEqual(['rice 50', 'salt 20']);
  });

  it('taken off the bill: Finish sends nothing more', async () => {
    server.refuse = noOil;
    await fill(THREE); await save();
    await removeLine(1);
    expect(text()).toContain('Finish');
    await save();
    expect(booked()).toEqual(['rice 50', 'salt 20']);
    expect(server.calls).toHaveLength(3);
  });

  it('what the lines share is locked, and so are the saved lines', async () => {
    server.refuse = noOil;
    await fill(THREE); await save();
    const locked = (label) => { let e = find((p) => p['aria-label'] === label || p.id === label); e = Array.isArray(e) ? e : [e]; return e.map((x) => { for (let n = x; n; n = n.parentNode) if (n.nodeName === 'FIELDSET' && props(n)?.disabled) return true; return false; }); };
    expect(locked('pf-supplier')).toEqual([true]);
    expect(locked('pf-billno')).toEqual([true]);
    expect(locked('Amount paid now')).toEqual([true]);
    expect(locked('Line total')).toEqual([true, false, true]);
  });

  it('a part payment is spread once', async () => {
    server.refuse = noOil;
    await fill(THREE); await set('pf-paidnow', '100'); await save();
    await set('Line total', '90', 1); await save();
    const paid = Object.fromEntries([...server.rows.values()].map((p) => [p.linked_product_id, p.paid_amount]));
    expect(paid).toEqual({ rice: 50, oil: 50, salt: 0 });
    expect([...server.rows.values()].every((p) => p.payment_type === 'CREDIT')).toBe(true);
  });
});

describe('what belongs to the whole bill', () => {
  it('the round off is on one line only, whichever line is sent last', async () => {
    await act(async () => root.unmount());
    server.gst = true; server.business = { gst_no: '32CCCCC2222C1Z7', state: 'Kerala', tax_mode: 'EXCLUSIVE' };
    for (const refused of ['oil', 'salt']) {   // salt is the last line: it carries it
      server.rows.clear(); server.calls = [];
      server.refuse = (p) => (p.linked_product_id === refused ? 'no' : null);
      await open();
      await fill(THREE);
      await act(async () => props(find((p) => /round/i.test(p['aria-label'] || p.id || '') && p.onChange)[0]).onChange({ target: { value: '0.4' } }));
      await save();
      server.refuse = null; await save();
      expect([...server.rows.values()].map((p) => p.billGst?.p_round_off).filter(Boolean), refused).toEqual([0.4]);
      expect(server.rows.size).toBe(3);
      if (refused === 'oil') await act(async () => root.unmount());
    }
  });

  it('a new selling price chosen at the first Save is set once the whole bill is in', async () => {
    Object.assign(PRODUCTS[0], { costPrice: 45, sellingPrice: 60 });
    const everywhere = (test) => all(document.body, test);
    server.refuse = noOil;
    await fill(THREE); await save();
    const box = everywhere((p, el) => el.nodeName === 'INPUT' && /selling price/i.test(p['aria-label'] || ''))[0];
    await act(async () => props(box).onChange({ target: { value: '70' } }));
    await act(async () => props(everywhere((p) => p['data-testid'] === 'price-change-confirm')[0]).onClick()); await wait();
    expect(server.prices).toEqual([]);
    await set('Line total', '90', 1); await save();
    expect(server.prices).toEqual([['rice', 70]]);
    delete PRODUCTS[0].costPrice; delete PRODUCTS[0].sellingPrice;
  });
});

describe('a line whose answer was lost', () => {
  it.each([['after it was saved', 'after'], ['before it was saved', 'before']])('%s: Save again books it once', async (_n, when) => {
    let once = true;
    server.lose = (p) => (p.linked_product_id === 'oil' && once ? ((once = false), when) : null);
    await fill(THREE); await save();
    expect(states()).toEqual(['Saved', 'Not confirmed. Press Save again', 'Saved']);
    await save();
    expect(booked()).toEqual(['oil 200', 'rice 50', 'salt 20']);
  });

  it('then refused: the row itself decides; unreadable stays unconfirmed', async () => {
    let once = true;
    server.lose = (p) => (p.linked_product_id === 'oil' && once ? ((once = false), 'after') : null);
    await fill(THREE); await save();
    server.refuse = () => 'signed out'; server.unread = true;
    await save();
    expect(states()).toContain('Not confirmed. Press Save again');
    server.unread = false;
    await save();
    expect(booked()).toEqual(['oil 200', 'rice 50', 'salt 20']);
    expect(new Set(server.calls.filter((p) => p.linked_product_id === 'oil').map((p) => p.id)).size).toBe(1);
  });
});
