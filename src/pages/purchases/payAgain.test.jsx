import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';

/** Record payment on a bill: after a payment without a clear answer the bill is read again before it can be paid again. */
globalThis.React = React;
const server = vi.hoisted(() => ({ paid: null, pays: null, lost: false, down: false, stale: false, told: null, register: null, wait: null }));
const LINES = [['L1', 'B1'], ['L2', 'B2']];
const rows = () => LINES.map(([id, bill]) => ({ id, bill_id: bill, bill_no: bill, supplier_id: 'sup', supplier_name: 'Supplier', date: '2026-12-01', created_at: `2026-12-01T0${id[1]}:00:00Z`, payment_type: 'CREDIT', total_amount: 500, paid_amount: server.paid[id] }));

vi.mock('../../lib/supabase', () => ({ supabase: { from: () => ({ select: () => ({ in: async (_c, ids) => {
  if (server.wait) await server.wait;
  return server.down ? { data: null, error: { message: 'down' } } : { data: rows().filter((r) => ids.includes(r.id)), error: null };
} }) }) } }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (t) => server.told.push(t) }) }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
const INWARD = { data: null, loading: false, refetch() {} };
vi.mock('../../components/reports/useGstr3bOutward', () => ({ useGstr3bInward: () => INWARD }));
const NONE = [];
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: NONE, inventoryLocations: NONE, loading: false }) }));
vi.mock('./components/BillRegister', () => ({ default: (props) => { server.register = props; return null; } }));
vi.mock('../../hooks/usePurchases', async () => {
  const { useState } = await import('react');
  return { usePurchases: () => {
    const [purchases, setPurchases] = useState(rows);
    // As the real one: a read that failed says nothing and leaves the list as it was.
    const refetch = async () => { if (!server.down && !server.stale) setPurchases(rows()); };
    return {
      purchases, purchaseReturns: NONE, supplierPayments: NONE, suppliers: NONE, loading: false, refetch,
      payPurchase: async ({ purchaseId, amount }) => {
        server.pays.push([purchaseId, amount]);
        if (server.refused) return { error: { code: 'P0001', message: 'no' } };
        server.paid[purchaseId] += amount;
        if (server.lost === purchaseId) return { error: { message: 'Failed to fetch' } };
        await refetch();
        return { success: true };
      },
    };
  } };
});

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c) || {}, c)) out.push(c); all(c, test, out); } } return out; };
let dom; let root;
const find = (test) => all(document.body, test);
const button = (word) => find((p, el) => el.nodeName === 'BUTTON' && el.textContent.includes(word))[0];
const settle = (fn) => act(async () => { await fn?.(); await new Promise((r) => { setTimeout(r, 15); }); });
const open = (...bills) => settle(() => { const list = server.register.bills.filter((b) => bills.includes(b.bill_no)); return list.length > 1 ? server.register.onBulkPay(list) : server.register.onPay(list[0]); });
const press = (word) => settle(() => props(button(word)).onClick());
const type = (value) => settle(() => props(find((p) => p.id === 'pay-amount')[0]).onChange({ target: { value } }));
const form = () => find((p) => p['data-testid'] === 'pay-dialog')[0];
const held = () => find((p) => p['data-testid'] === 'pay-held')[0];
const due = (bill) => server.register.bills.find((b) => b.bill_no === bill).due;

beforeEach(async () => {
  Object.assign(server, { paid: { L1: 0, L2: 0 }, pays: [], lost: 'L1', down: false, stale: false, refused: false, told: [], register: null, wait: null });
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  vi.stubGlobal('confirm', vi.fn(() => true)); window.confirm = globalThis.confirm;
  vi.spyOn(console, 'error').mockImplementation(() => {});
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { default: Page } = await import('./index.jsx');
  root = createRoot(dom.container);
  await settle(() => root.render(<MemoryRouter initialEntries={['/purchases']}><Page /></MemoryRouter>));
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });
const payLost = async () => { await open('B1'); await type('100'); await press('Record payment'); };

describe('a payment without a clear answer', () => {
  it('the list is read again: the bill shows 100 paid and 400 due, and says so', async () => {
    await payLost();
    expect(server.pays).toEqual([['L1', 100]]);
    expect(due('B1')).toBe(400);
    expect(server.told.at(-1)).toMatch(/100\.00 is paid on this bill of Supplier, ₹400\.00 is still due/);
    await open('B1');
    expect(form().textContent).toContain('400.00');
  });

  it('until the server has answered the bill cannot be paid again; the other one can', async () => {
    let answer; server.wait = new Promise((ok) => { answer = ok; });
    await payLost();
    await open('B1');
    expect(form()).toBeUndefined();
    expect(held().textContent).toContain('Reading the bill again');
    await open('B2');
    expect(held()).toBeUndefined();
    expect(form()).toBeTruthy();
    await open('B1');
    await settle(answer);
    expect(form().textContent).toContain('400.00');   // the dialog that waited has the new figures
    expect(server.pays).toHaveLength(1);
  });

  it('the read fails: said, and "Reload and check" lets go once it is read', async () => {
    server.down = true;
    await payLost();
    expect(server.told.at(-1)).toMatch(/could not be read again/);
    await open('B1');
    expect(form()).toBeUndefined();
    await press('Reload and check');
    expect(form()).toBeUndefined();
    server.down = false;
    await press('Reload and check');
    expect(held()).toBeUndefined();
    expect(form().textContent).toContain('400.00');
  });

  it('the server answers but the list stays old: still held', async () => {
    server.stale = true;
    await payLost();
    await open('B1');
    expect(due('B1')).toBe(500);
    expect(form()).toBeUndefined();
    expect(button('Reload and check')).toBeTruthy();
  });

  it('several bills at once: the one that was paid and the one without an answer are both read again', async () => {
    server.lost = 'L2'; server.down = true;
    await open('B1', 'B2'); await type('600'); await press('Record payment');
    expect(server.pays).toEqual([['L1', 500], ['L2', 100]]);
    await open('B2');
    expect(form()).toBeUndefined();
    server.down = false;
    await press('Reload and check');
    expect([due('B1'), due('B2')]).toEqual([0, 400]);
    expect(form().textContent).toContain('400.00');
  });

  it('a plain refusal holds nothing', async () => {
    server.refused = true;
    await payLost();
    await open('B1');
    expect(form()).toBeTruthy();
    expect(held()).toBeUndefined();
  });
});
