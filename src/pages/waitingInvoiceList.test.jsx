import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';
import { calm, emptyDevice, rest, tracked } from '../test/calm';

/**
 * A sales invoice that waits in this computer's queue, on the Invoices list and its own page. Real pages, hooks,
 * device copy, queue and sending; the server is a stand-in that writes a named client's invoice once, with its number.
 */
globalThis.React = React;
const S = vi.hoisted(() => ({}));
vi.mock('../lib/supabase', () => {
  const q = (t) => {
    const only = [];
    const run = async () => { if (S.slow === t) await new Promise((r) => { setTimeout(r, 120); }); return answer(); };
    const answer = () => (S.down ? { data: null, error: new TypeError('Failed to fetch') }
      : { data: (S.rows[t] || []).filter((r) => only.every(([c, v]) => v.includes(r[c]))).map((r) => ({ ...r })), error: null });
    const px = new Proxy(() => px, { get: (_t, k) => (k === 'then' ? (ok, no) => tracked(run).then(ok, no)
      : k === 'in' ? (c, v) => { only.push([c, v]); return px; } : k === 'url' ? undefined : () => px) });
    return px;
  };
  const rpc = async (name, p) => {
    if (!S.sends) return { data: null, error: new TypeError('Failed to fetch') };
    S.sent.push(name);
    if (S.refuses) return { data: null, error: { code: 'P0001', status: 400, message: 'month closed' } };
    if (name === 'process_sale' && !S.rows.sales.some((s) => s.id === p.p_id)) {
      S.rows.sales.push({ id: p.p_id, tenant_id: 't1', shopId: p.p_shop_id, totalAmount: p.p_total_amount, paidAmount: p.p_paid_amount || 0, date: p.p_date, created_at: '2026-12-22T10:00:00Z', items: [] });
      S.rows.invoices.push({ id: `INV-${p.p_id}`, tenant_id: 't1', sale_id: p.p_id, client_id: p.p_shop_id, client_name: 'First Stores', invoice_number: 'INV-0042', invoice_date: p.p_date, grand_total: p.p_total_amount, paid_amount: p.p_paid_amount || 0, payment_status: 'UNPAID', items: p.p_items, created_at: '2026-12-22T10:00:00Z' });
    }
    return { data: null, error: null };
  };
  return { supabase: { from: q, rpc }, restRpc: rpc, restInsert: vi.fn(async () => { S.sent.push('insert'); return { error: null }; }), restUpdate: vi.fn(async () => { S.sent.push('update'); return { error: null }; }) };
});
vi.mock('../lib/offline/mode.js', async (o) => ({ ...(await o()), localFirstEnabled: () => S.local, outboxEnabled: () => S.local, isElectron: () => S.desktop }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: S.shop, currentTenant: { plan: 'PRO' }, businessProfile: {} }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, isOwner: true, hasPermission: () => true }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {} }) }));
vi.mock('../context/OfflineContext', () => ({ useOffline: () => S.counts }));
vi.mock('../hooks/useEstimates', () => ({ useEstimates: () => ({ estimates: [] }) }));
vi.mock('../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../hooks/useRefetchOnFocus', () => ({ default: () => {} }));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const find = (t, el = document.body, out = []) => { for (const c of el.childNodes || []) if (c.nodeType === 1) { if (t(props(c), c)) out.push(c); find(t, c, out); } return out; };
const wait = (ms = 60) => calm(() => act(async () => { await new Promise((r) => { setTimeout(r, 4); }); }), ms);
const text = () => document.body.textContent;
const rows = () => find((_p, el) => el.nodeName === 'TR').map((r) => r.textContent).filter((t) => /₹/.test(t));
const waits = () => rows().filter((t) => /Waiting to sync/.test(t));
const buttons = (re) => find((_p, el) => el.nodeName === 'BUTTON' && re.test(el.textContent)).map((b) => b.textContent);
let dom; let root; let R; let Pages; let outbox; let device;
const show = async (at = '/invoices') => {
  root = R.createRoot(dom.container);
  await act(async () => root.render(<R.MemoryRouter initialEntries={[at]}><R.Routes>
    <R.Route path="/invoices" element={<Pages.List />} /><R.Route path="/invoices/:invoiceId" element={<Pages.One />} /><R.Route path="/documents/new" element={<Pages.New />} /></R.Routes></R.MemoryRouter>));
  await wait(150);
};
const leave = async () => { if (root) await act(async () => root.unmount()); root = null; };
const reload = async (at) => { await leave(); await show(at); };
const bill = (id, more) => outbox.enqueue({ table: 'process_sale', type: 'rpc', payload: { p_id: id, p_tenant_id: 't1', p_shop_id: 'c1', p_total_amount: 100, p_paid_amount: 0, p_payment_method: 'CREDIT', p_payment_status: 'PENDING', p_date: '2026-12-22', p_items: [{ id: 'X1', quantity: 2, name: 'Rice', rate: 50, taxRate: 0 }], ...more } });
/** What New document writes beside the bill when the queue took it and the check of it passed. */
const kept = async (id) => device.upsertCachedRow('invoices', (await import('../lib/waitingInvoice')).waitingInvoiceRow({ saleId: id, tenantId: 't1', client: { id: 'c1', name: 'First Stores' }, totalAmount: 100, paidAmount: 0, date: '2026-12-22' }));
const refuse = async () => { for (const op of await outbox.allOps()) await outbox.bumpAttempts(op.opId, { status: 'FAILED' }); };

beforeEach(async () => {
  await emptyDevice();
  Object.assign(S, { local: true, desktop: false, shop: 't1', down: false, sends: false, refuses: false, slow: null, sent: [], counts: { pendingCount: 0, failedCount: 0 },
    rows: { clients: [{ id: 'c1', tenant_id: 't1', name: 'First Stores', outstanding_balance: 0, created_at: '2026-12-01T10:00:00Z' }], sales: [],
      invoices: [{ id: 'INV-OLD', tenant_id: 't1', sale_id: 'OLD', client_id: 'c1', client_name: 'First Stores', invoice_number: 'INV-0041', invoice_date: '2026-12-20', grand_total: 70, paid_amount: 0, payment_status: 'UNPAID', items: [], created_at: '2026-12-20T10:00:00Z' }] } });
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; window.localStorage.clear();
  vi.stubGlobal('navigator', { onLine: true, userAgent: 'test' });
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
  R = { ...(await import('react-router-dom')), createRoot: (await import('react-dom/client')).createRoot };
  outbox = await import('../lib/offline/outbox'); device = await import('../lib/offline/hookAdapter');
  outbox.setActiveOwner('t1'); await outbox.clearOps();
  Pages = { List: (await import('./Invoices.jsx')).default, One: (await import('./invoices/InvoiceDetail.jsx')).default, New: (await import('./documents/CreateDocument.jsx')).default };
});
afterEach(async () => { await leave(); await rest(); await outbox.clearOps(); outbox.setActiveOwner(null); dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });

describe.each([['web', false], ['desktop', true]])('%s', (_n, desktop) => {
  beforeEach(() => { S.desktop = desktop; });

  it.each([['the lists can be read', false], ['nothing can be read', true]])('only the queue has the bill, %s: on the list, waiting, counted once', async (_w, down) => {
    await show(); await leave();   // this computer has its copies
    S.down = down; await bill('W1'); await show();
    expect(waits()).toHaveLength(1); expect(waits()[0]).toMatch(/First Stores.*₹100/); expect(waits()[0]).toMatch(/Number on sync/);
    expect(rows()).toHaveLength(2); expect(text()).toMatch(/Total billed₹170\.002 invoices/);
    await reload(); expect(waits()).toHaveLength(1);
  });
  it('fifty of the same day: the waiting one is the first row of the first page', async () => {
    S.rows.invoices = Array.from({ length: 50 }, (_, i) => ({ ...S.rows.invoices[0], id: `INV-D${i}`, sale_id: `D${i}`, invoice_number: `INV-${1000 + i}`, invoice_date: '2026-12-22' }));
    await bill('W1'); await show();
    expect(rows()).toHaveLength(50); expect(rows()[0]).toMatch(/Waiting to sync/); expect(rows()[1]).toMatch(/INV-1049/);
  });
  it('New document kept its row too: one row, not two', async () => {
    await bill('W1'); await kept('W1'); await show();
    expect(waits()).toHaveLength(1); expect(rows()).toHaveLength(2); expect(text()).toMatch(/Total billed₹170/);
  });
  it.each([['only the queue has it', false], ['New document kept its row', true]])('sent while the page is open, %s: the server\'s invoice, once', async (_w, row) => {
    await bill('W1'); if (row) await kept('W1'); S.counts = { pendingCount: 1, failedCount: 0 }; await show(); expect(waits()).toHaveLength(1);
    S.sends = true; await act(async () => { await (await import('../lib/offline/syncEngine')).pushOutbox(); }); expect(await outbox.allOps()).toEqual([]);
    await reload();
    expect(waits()).toHaveLength(0); expect(rows().filter((t) => /INV-0042/.test(t))).toHaveLength(1); expect(rows()).toHaveLength(2); expect(text()).toMatch(/Total billed₹170/);
  });
  it.each([['only the queue has it', false], ['New document kept its row', true]])('refused for good, %s: not on the list, not counted; tried again, it waits again', async (_w, row) => {
    await bill('W1'); if (row) await kept('W1'); await refuse(); await show();
    expect(waits()).toHaveLength(0); expect(rows()).toHaveLength(1); expect(text()).toMatch(/Total billed₹70\.001 invoice/);
    await outbox.resetFailed(); await reload(); expect(waits()).toHaveLength(1);
  });
  it('Share is in the menu of a live invoice, not of a cancelled one', async () => {
    S.rows.invoices.push({ ...S.rows.invoices[0], id: 'INV-GONE', sale_id: 'GONE', invoice_number: 'INV-0040', status: 'CANCELLED' });
    await show();
    for (const [no, there] of [['INV-0041', 1], ['INV-0040', 0]]) {
      const menu = () => find((p, el) => el.nodeName === 'BUTTON' && p['aria-label'] === `Invoice ${no}`)[0];
      const click = () => act(async () => { props(menu()).onClick({ stopPropagation() {}, preventDefault() {}, currentTarget: menu() }); });
      await click(); await wait();
      expect(buttons(/View and print/)).toHaveLength(1);
      expect(buttons(/Share on WhatsApp/)).toHaveLength(there);
      await click(); await wait();
    }
  });
  it('a walk-in bill and another shop\'s bill make no invoice here', async () => {
    await bill('W1', { p_shop_id: null }); await bill('W2', { p_tenant_id: 't2' }); await show();
    expect(waits()).toHaveLength(0); expect(rows()).toHaveLength(1);
  });
  it('changed before it was sent: with the changed total', async () => {
    await bill('W1'); await outbox.enqueue({ table: 'edit_sale', type: 'rpc', payload: { p_id: 'W1', p_tenant_id: 't1', p_shop_id: 'c1', p_total_amount: 80, p_paid_amount: 0, p_payment_status: 'PENDING', p_date: '2026-12-22', p_items: [] } }); await show();
    expect(waits()).toHaveLength(1); expect(waits()[0]).toMatch(/₹80/);
  });
  it('part paid and paid: as the server will book it', async () => {
    await bill('W1', { p_paid_amount: 30, p_payment_status: 'PARTIAL', p_payment_method: 'CASH' }); await bill('W2', { p_paid_amount: null, p_payment_status: 'PAID', p_payment_method: 'CASH' }); await show();
    expect(waits().filter((t) => /Part paid/.test(t))).toHaveLength(1); expect(waits().find((t) => /Part paid/.test(t))).toMatch(/Due ₹70/);
    expect(waits().find((t) => !/Part paid/.test(t))).toMatch(/Paid/);
  });
  it('no action on it reaches the server: only Duplicate, and the reason', async () => {
    await bill('W1'); S.sends = true; const before = JSON.stringify(await outbox.allOps()); await show();
    const menu = find((p, el) => el.nodeName === 'BUTTON' && p['aria-haspopup'] === 'menu' && !/INV-/.test(p['aria-label'] || ''));
    expect(menu).toHaveLength(1);
    await act(async () => props(menu[0]).onClick({ stopPropagation() {}, preventDefault() {} })); await wait();
    expect(find((p) => p.role === 'menuitem').map((el) => el.textContent.replace(/New invoice, same items/, ''))).toEqual(['Duplicate']);
    // Icon, gaps and padding take 72, "New invoice, same items" 136 and "Duplicate" up to 66: cut in the menu of 236.
    expect(find((p) => p.role === 'menu').map((el) => props(el).style.width >= 274)).toEqual([true]);
    expect(text()).toMatch(/It gets its invoice number when it reaches the server/);
    await reload('/invoices/INV-W1');
    expect(text()).toMatch(/Number on sync/); expect(text()).toMatch(/Rice/);
    expect(buttons(/Record|Remind|Share|Print|e-Way|delivery|credit note/i)).toEqual([]); expect(buttons(/^\s*Duplicate$/)).toHaveLength(1);
    expect(S.sent).toEqual([]); expect(JSON.stringify(await outbox.allOps())).toBe(before);
  });
  it('Duplicate fills a new document with its client and items, also when the clients come last', async () => {
    await bill('W1'); S.slow = 'clients'; await show('/documents/new?type=SALES_INVOICE&duplicate=INV-W1');
    expect(text()).toMatch(/First Stores/); expect(text()).toMatch(/Rice/); expect(await outbox.allOps()).toHaveLength(1);
  });
});

/** The page stays open and the header's counts change, as they do when the queue does. */
const stays = async (counts) => {
  S.counts = counts; let again; const Page = () => { const [, set] = React.useState(0); React.useEffect(() => { again = () => set((n) => n + 1); }, []); return <Pages.List />; };
  root = R.createRoot(dom.container); await act(async () => root.render(<R.MemoryRouter><Page /></R.MemoryRouter>)); await wait(150);
  return async (next, ms = 60) => { S.counts = next; await act(async () => again()); await wait(ms); };
};
/** The queue sends what it has; the server writes the bill and its invoice. */
const taken = async () => { S.sends = true; for (const op of await outbox.allOps()) { await (await import('../lib/supabase')).restRpc('process_sale', op.payload); await outbox.removeOp(op.opId); } };
const QUIET = 1500;   // hooks/useLeftQueue
describe('sent while the page is open: the row stays until the list has the server\'s', () => {
  const arrived = () => rows().filter((t) => /INV-0042/.test(t)).length;
  const never = async (ms = 9000) => { for (const until = Date.now() + ms; Date.now() < until && !arrived();) { expect(waits()).toHaveLength(1); await wait(20); } expect(arrived()).toBe(1); expect(waits()).toHaveLength(0); expect(rows()).toHaveLength(2); };
  it('a slow read', async () => {
    await bill('W1'); const count = await stays({ pendingCount: 1, failedCount: 0 }); expect(waits()).toHaveLength(1);
    S.slow = 'invoices'; await taken(); await count({ pendingCount: 0, failedCount: 0 }, 0); await never();
  }, 20000);
  it('the first read fails: read again', async () => {
    await bill('W1'); const count = await stays({ pendingCount: 1, failedCount: 0 });
    await taken(); S.down = true; await count({ pendingCount: 0, failedCount: 0 }, QUIET + 200); expect(waits()).toHaveLength(1);
    S.down = false; await never();
  }, 20000);
  it('refused for good, then taken by the queue\'s own next try', async () => {
    await bill('W1'); const count = await stays({ pendingCount: 1, failedCount: 0 });
    await refuse(); await count({ pendingCount: 1, failedCount: 1 }, QUIET + 200); expect(rows()).toHaveLength(1);
    await taken(); await count({ pendingCount: 0, failedCount: 0 }, QUIET + 300); expect(arrived()).toBe(1); expect(rows()).toHaveLength(2);
  }, 20000);
});

it('the header\'s counts change while the page is open: sent, the list is read once; refused, the row goes', async () => {
  await bill('W1'); await bill('W2'); S.counts = { pendingCount: 2, failedCount: 0 };
  let again; const Page = () => { const [, set] = React.useState(0); React.useEffect(() => { again = () => set((n) => n + 1); }, []); return <Pages.List />; };
  root = R.createRoot(dom.container); await act(async () => root.render(<R.MemoryRouter><Page /></R.MemoryRouter>)); await wait(150);
  expect(waits()).toHaveLength(2);
  const [one] = await outbox.allOps(); await outbox.bumpAttempts(one.opId, { status: 'FAILED' }); S.counts = { pendingCount: 2, failedCount: 1 };
  await act(async () => again()); await wait(150); expect(waits()).toHaveLength(1);
  S.sends = true; const two = (await outbox.allOps()).find((o) => o.status !== 'FAILED');
  await (await import('../lib/supabase')).restRpc('process_sale', two.payload); await outbox.removeOp(two.opId); S.counts = { pendingCount: 1, failedCount: 1 };
  await act(async () => again()); await wait(1800);
  expect(waits()).toHaveLength(0); expect(rows().filter((t) => /INV-0042/.test(t))).toHaveLength(1);
});

it('a shop that keeps nothing on this computer: its list as before', async () => {
  S.local = false; await show(); expect(rows()).toHaveLength(1); expect(waits()).toHaveLength(0);
});
