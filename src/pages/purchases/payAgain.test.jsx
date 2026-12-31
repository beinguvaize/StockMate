import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';
import { LIST_WAIT_MS } from '../../hooks/usePayCheck';

/**
 * One rule for every supplier payment sent from the Purchases page: when its answer
 * was not a plain yes, the bill is read again before it can be paid again.
 */
globalThis.React = React;
const server = vi.hoisted(() => ({}));
const LINES = [['L1', 'B1'], ['L2', 'B2']];
const rows = () => LINES.map(([id, bill]) => ({ id, bill_id: bill, bill_no: bill, supplier_id: 'sup', supplier_name: 'Supplier', date: '2026-12-01', created_at: `2026-12-01T0${id[1]}:00:00Z`, payment_type: 'CREDIT', total_amount: 500, paid_amount: server.paid[id] }));

vi.mock('../../lib/supabase', () => ({ supabase: { from: () => ({ select: () => ({
  in: async (_c, ids) => {
    if (server.wait && server.pays.length) await server.wait;   // the read after a payment, not the one before it
    return server.down ? { data: null, error: { message: 'down' } } : { data: rows().filter((r) => ids.includes(r.id)), error: null };
  },
  eq: (_c, id) => ({ maybeSingle: async () => ({ data: server.payments.get(id) || null, error: null }) }),
}) }) } }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: {} }) }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: (t) => server.told.push(t), removeNotification: (n) => server.gone.push(server.told[n - 1]) }) }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
const INWARD = { data: null, loading: false, refetch() {} };
vi.mock('../../components/reports/useGstr3bOutward', () => ({ useGstr3bInward: () => INWARD }));
const NONE = [];
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: NONE, inventoryLocations: NONE, loading: false }) }));
vi.mock('./components/BillRegister', () => ({ default: (props) => { server.register = props; return null; } }));
vi.mock('./components/MultiPurchaseForm', () => ({ default: (props) => { server.entry = props; return null; } }));
vi.mock('./components/BillEditForm', () => ({ default: (props) => { server.edit = props; return null; } }));
vi.mock('../../hooks/usePurchases', async () => {
  const { useState } = await import('react');
  return { usePurchases: () => {
    const [purchases, setPurchases] = useState(rows);
    // As the real one: a read that failed says nothing and leaves the list as it was.
    const refetch = async () => { if (!server.down && !server.stale) setPurchases(rows()); };
    return {
      purchases, purchaseReturns: NONE, supplierPayments: NONE, suppliers: NONE, loading: false, refetch,
      editPurchaseBill: async () => { server.edits += 1; return { error: null }; },
      // settle_purchase_payment: one payment for each id, never more than the line owes.
      payPurchase: async ({ purchaseId, amount, attemptId }) => {
        server.pays.push([purchaseId, amount]);
        const id = attemptId || `made-${server.pays.length}`;
        if (server.refused) return { id, error: { code: 'P0001', message: 'no' } };
        if (server.payments.has(id)) return { error: { code: '23505', message: 'duplicate key value violates unique constraint "supplier_payments_pkey"' } };
        if (amount > 500 - server.paid[purchaseId] + 0.005) return { error: { code: 'P0001', message: 'more than this bill still owes' } };
        server.paid[purchaseId] += amount;
        server.payments.set(id, { id, amount, purchase_id: purchaseId, deleted_at: null });
        if (server.twice) return { error: { code: 'P0001', message: 'more than this bill still owes' } };
        if (server.found) return { success: true, found: true };   // looked up by the hook; its own re-read failed
        if (server.lost === purchaseId) return { id, error: { message: 'Failed to fetch' } };
        await refetch();
        return { success: true };
      },
    };
  } };
});

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c) || {}, c)) out.push(c); all(c, test, out); } } return out; };
let dom; let root; let go;
const find = (test) => all(document.body, test);
const button = (word) => find((p, el) => el.nodeName === 'BUTTON' && el.textContent.includes(word))[0];
const settle = (fn) => act(async () => { await fn?.(); await new Promise((r) => { setTimeout(r, 15); }); });
const bill = (no) => server.register.bills.find((b) => b.bill_no === no);
const open = (...nos) => settle(() => (nos.length > 1 ? server.register.onBulkPay(nos.map(bill)) : server.register.onPay(bill(nos[0]))));
const press = (word) => settle(() => props(button(word)).onClick());
const type = (value) => settle(() => props(find((p) => p.id === 'pay-amount')[0]).onChange({ target: { value } }));
const form = () => find((p) => p['data-testid'] === 'pay-dialog')[0];
const held = () => find((p) => p['data-testid'] === 'pay-held')[0];
const due = (no) => bill(no).due;
const READ = /Read again from the server/;

beforeEach(async () => {
  Object.assign(server, { paid: { L1: 0, L2: 0 }, payments: new Map(), pays: [], edits: 0, lost: 'L1', twice: false, found: false, down: false, stale: false, refused: false, told: [], gone: [], register: null, entry: null, edit: null, wait: null });
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  vi.stubGlobal('confirm', vi.fn(() => true)); window.confirm = globalThis.confirm;
  vi.stubGlobal('alert', vi.fn());
  vi.spyOn(console, 'error').mockImplementation(() => {});
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter, useNavigate } = await import('react-router-dom');
  const Menu = () => { const nav = useNavigate(); React.useEffect(() => { go = nav; }, [nav]); return null; };
  const { default: Page } = await import('./index.jsx');
  root = createRoot(dom.container);
  await settle(() => root.render(<MemoryRouter initialEntries={['/purchases']}><Menu /><Page /></MemoryRouter>));
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });
const pay100 = async () => { await open('B1'); await type('100'); await press('Record payment'); };

describe('"Record payment": the answer was not a plain yes', () => {
  it('lost: the list is read again, the bill shows 100 paid and 400 due, and it is said', async () => {
    await pay100();
    expect(server.pays).toEqual([['L1', 100]]);
    expect(due('B1')).toBe(400);
    expect(server.told.at(-1)).toMatch(/100\.00 is paid on bill B1 of .* \(Supplier\), ₹400\.00 is still due/);
    await open('B1');
    expect(form().textContent).toContain('400.00');
  });

  it('refused, because another device had paid: the list shows what is owed now', async () => {
    server.paid.L1 = 450;
    await pay100();
    expect(due('B1')).toBe(50);
    await open('B1');
    expect(form().textContent).toContain('50.00');
  });

  it('until the server has answered the bill cannot be paid again; the other one can', async () => {
    let answer; server.wait = new Promise((ok) => { answer = ok; });
    await pay100();
    await open('B1');
    expect(form()).toBeUndefined();
    expect(held().textContent).toContain('being read again first');
    await open('B1', 'B2');
    expect(form()).toBeUndefined();
    await open('B2');
    expect(held()).toBeUndefined();
    await type('30');
    await settle(answer);
    expect(find((p) => p.id === 'pay-amount').map((el) => props(el).value)).toEqual(['30']);   // what was typed for the other bill stays
    expect(server.pays).toHaveLength(1);
  });

  it('a dialog that waited opens with the new figures', async () => {
    let answer; server.wait = new Promise((ok) => { answer = ok; });
    await pay100(); await open('B1');
    await settle(answer);
    expect(form().textContent).toContain('400.00');
  });

  it('the read fails: said, and "Reload and check" lets go once it is read', async () => {
    server.down = true;
    await pay100();
    expect(server.told.at(-1)).toMatch(/could not be read again.*Reload and check/);
    await open('B1');
    expect(form()).toBeUndefined();
    await press('Reload and check');
    expect(form()).toBeUndefined();
    server.down = false;
    await press('Reload and check');
    expect(held()).toBeUndefined();
    expect(form().textContent).toContain('400.00');
  });

  it('the server answers but the list stays old: still held, and said after a while', async () => {
    const real = globalThis.setTimeout;
    vi.stubGlobal('setTimeout', (fn, ms, ...a) => real(fn, ms === LIST_WAIT_MS ? 5 : ms, ...a));
    server.stale = true;
    await pay100();
    expect(server.told.at(-1)).toMatch(/could not be read again/);
    await open('B1');
    expect(due('B1')).toBe(500);
    expect(form()).toBeUndefined();
    expect(button('Reload and check')).toBeTruthy();
  });

  it('two bills, one after the other, neither read: both stay held', async () => {
    server.down = true;
    await pay100();
    server.lost = 'L2';
    await open('B2'); await type('100'); await press('Record payment');
    for (const no of ['B1', 'B2']) { await open(no); expect(form(), no).toBeUndefined(); }
    server.down = false;
    await press('Reload and check');
    expect([due('B1'), due('B2')]).toEqual([400, 400]);
  });

  it('several bills at once, the second without an answer: both show what is paid', async () => {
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

  it('refused, but found by looking it up: recorded, and the list shows it', async () => {
    server.found = true;
    await pay100();
    expect(server.told[0]).toMatch(/Payment of ₹100\.00 recorded/);
    expect(due('B1')).toBe(400);
  });

  it('found, but the list cannot be read again: recorded, and the bill cannot be paid', async () => {
    server.found = true; server.down = true;
    await pay100();
    expect(server.told).toEqual([expect.stringMatching(/recorded/), expect.stringMatching(/could not be read again/)]);
    await open('B1');
    expect(form()).toBeUndefined();
  });

  it('a plain yes: nothing is held and nothing more is said', async () => {
    server.lost = null;
    await pay100();
    expect(due('B1')).toBe(400);
    expect(server.told.filter((t) => READ.test(t))).toEqual([]);
    await open('B1');
    expect(form()).toBeTruthy();
  });
});

describe('"Paid now" of a bill saved in parts', () => {
  const kept = [{ id: 'L1', supplier_id: 'sup', payment_type: 'CREDIT', total_amount: 500, paid_amount: 100, date: '2026-12-01' }];
  const save = () => settle(() => server.entry.onSave({ header: { supplier_id: 'sup', date: '2026-12-01', payment_type: 'CREDIT', paid_now: '150' }, items: [], kept }));
  const enter = async () => { server.paid.L1 = 100; await settle(() => go('/purchases?new=1')); };
  const leave = () => settle(() => server.entry.onBack());

  it('recorded, but the answer was a refusal: found by looking it up, and the list shows it', async () => {
    server.twice = true;
    await enter(); await save();
    expect(server.paid.L1).toBe(150);
    expect(server.told.some((t) => /not recorded/.test(t))).toBe(false);
    await leave();
    expect(due('B1')).toBe(350);
    await open('B1');
    expect(form().textContent).toContain('350.00');
  });

  it('the answer is lost, Save again finds it: 150 paid once, and the list shows it', async () => {
    await enter(); server.down = true; await save();
    server.down = false; await save();
    expect(server.paid.L1).toBe(150);
    await leave();
    expect(due('B1')).toBe(350);
    expect(server.told.at(-1)).toMatch(/150\.00 is paid on bill B1/);
  });

  it('the answer is lost: "being read again now" goes once the bill is read, not before', async () => {
    const WAIT = /being read again now/;
    await enter(); server.down = true; await save();
    expect(server.told.filter((t) => WAIT.test(t))).toHaveLength(1);
    expect(server.gone.filter((t) => WAIT.test(t))).toEqual([]);
    server.down = false; await save();
    expect(server.gone.filter((t) => WAIT.test(t))).toHaveLength(1);
  });

  it('found, but the list cannot be read again: the bill cannot be paid', async () => {
    server.twice = true; server.down = true;
    await enter(); await save(); await leave();
    await open('B1');
    expect(form()).toBeUndefined();
    expect(button('Reload and check')).toBeTruthy();
  });

  it('another device paid first: the refusal is said, and the list shows what is owed now', async () => {
    await enter(); server.paid.L1 = 480; await save(); await leave();
    expect(server.told.join(' ')).toContain('more than this bill still owes');
    expect(due('B1')).toBe(20);
  });
});

describe('"Paid now" on Edit bill', () => {
  const edit = () => settle(() => server.register.onEdit(bill('B1')));
  const save = () => settle(() => server.edit.onSave({ billId: 'B1', supplierId: 'sup', paymentType: 'CREDIT', date: '2026-12-01', paidNow: 50, lines: [{ id: 'L1', total_amount: 500 }] }));

  it('another device had paid: nothing is saved, and the list shows what is owed now', async () => {
    await edit(); server.paid.L1 = 480; await save();
    expect([server.pays, server.edits]).toEqual([[], 0]);   // seen before anything is sent
    expect(server.told.join(' ')).toContain('₹480.00 is paid on this bill now');
    await settle(() => server.edit.onCancel());
    expect(due('B1')).toBe(20);
  });

  it('refused, but found by looking it up: the list shows it', async () => {
    server.found = true;
    await edit(); await save();
    expect(due('B1')).toBe(450);
  });

  it('what is paid cannot be asked first, and the server then refuses: its words are said, and the bill waits until it is read', async () => {
    await edit(); server.paid.L1 = 480; server.down = true; await save();
    expect([server.pays, server.edits]).toEqual([[['L1', 50]], 1]);
    expect(server.paid.L1).toBe(480);
    expect(server.told.join(' ')).toContain('more than this bill still owes');
    server.down = false;
    await save();   // still held: this press only reads it again
    expect(server.pays).toHaveLength(1);
    expect(due('B1')).toBe(20);
  });

  it('while the bill could not be read again it takes no payment, and saves nothing', async () => {
    server.down = true;
    await pay100(); await edit(); await save();
    expect(server.pays).toHaveLength(1);
    expect(server.edits).toBe(0);
    expect(server.told.some((t) => /Nothing was saved/.test(t))).toBe(true);
    server.down = false; server.lost = null;
    await save();   // still held: this press reads it again
    expect(server.pays).toHaveLength(1);
    await save();
    expect(server.paid.L1).toBe(150);
  });
});
