import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';
import { calm, emptyDevice, rest, tracked } from '../../test/calm';
import { computePurchaseLineTax } from '../../lib/purchaseLineTax';

/**
 * Edit bill works its amounts out once, from the shop's profile and from two questions to
 * the server (does it keep purchase GST, does it keep bill totals with GST). It opens only
 * when all three have answered, so a bill saved with nothing changed goes out as it was.
 * The real page, the real usePurchases and the real form; only the server is made up.
 */
globalThis.React = React;
const S = vi.hoisted(() => ({}));
vi.mock('../../lib/supabase', () => {
  const from = (table) => {
    const q = { cols: '', one: false };
    const run = async () => {
      const ask = table === 'purchases' && (q.cols === 'tax_rate' || q.cols === 'prices_include_gst') ? q.cols : null;
      if (ask) { S.asked.push(ask); await S.wait[ask]; return S.fail.has(ask) ? { data: null, error: { message: 'Failed to fetch' } } : { data: null, error: S.old ? { code: '42703', message: `column purchases.${ask} does not exist` } : null }; }
      return { data: q.one ? null : table === 'purchases' ? S.lines.map((l) => ({ ...l })) : [], error: null };
    };
    const chain = new Proxy(() => chain, { get: (_t, k) => {
      if (k === 'then') return (ok, no) => (q.cols === 'tax_rate' || q.cols === 'prices_include_gst' ? run() : tracked(run)).then(ok, no);
      if (k === 'select') return (cols) => { q.cols = cols; return chain; };
      if (k === 'maybeSingle') return () => { q.one = true; return chain; };
      return () => chain;
    } });
    return chain;
  };
  const channel = () => { const c = { on: () => c, subscribe: () => c }; return c; };
  return { probeConnectivity: async (_ms, get) => { try { return (await get('health', {})).ok; } catch { return false; } }, supabase: { from, channel, removeChannel() {}, rpc: async () => ({ data: null, error: null }) }, restInsert: vi.fn(), restUpdate: vi.fn(),
    restRpc: async (fn, p) => { if (fn === 'edit_purchase_bill') S.sent.push(p); return { data: null, error: null }; } };
});
vi.mock('../../lib/offline/mode.js', async (o) => ({ ...(await o()), localFirstEnabled: () => false, outboxEnabled: () => false }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => { [, S.redraw] = React.useReducer((x) => x + 1, 0); return { currentTenantId: 't1', businessProfile: S.profile, reloadBusinessProfile: S.reload }; } }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {}, removeNotification() {} }) }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
const INWARD = { data: null, loading: false, refetch() {} };
vi.mock('../../components/reports/useGstr3bOutward', () => ({ useGstr3bInward: () => INWARD }));
const ITEMS = [{ id: 'p1', name: 'Item', unit: 'PCS', stock: 1 }];
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: ITEMS, inventoryLocations: [], loading: false }) }));
vi.mock('../../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../../hooks/useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('./components/BillRegister', () => ({ default: (p) => { S.register = p; return null; } }));
const HOME = '32AAAAA0000A1Z5';
const SUPPLIERS = [{ id: 'sup', name: 'Supplier', gstin: '32AAAAA0000A1Z5' }];
vi.mock('../../hooks/usePeople', () => ({ usePeople: () => ({ suppliers: SUPPLIERS, loading: false }) }));

const SHOP = { id: 'shop', gst_no: '32CCCCC2222C1Z7', state: 'Kerala', tax_mode: 'EXCLUSIVE' };
const r2 = (n) => Math.round(n * 100) / 100;
const line = (id, amount, withGst) => {
  const t = computePurchaseLineTax({ amount, rate: 18, business: SHOP, supplierGstin: HOME, inclusive: withGst });
  return { id, bill_id: 'B1', bill_no: 'N-7', tenant_id: 't1', supplier_id: 'sup', supplier_name: 'Supplier', linked_product_id: 'p1', quantity: 1, date: '2026-12-20', created_at: '2026-12-20T10:00:00Z', payment_type: 'CREDIT',
    total_amount: t.billTotal, paid_amount: 0, round_off: null, prices_include_gst: withGst, tax_rate: 18, taxable_amount: t.taxable, cgst_amount: t.cgst, sgst_amount: t.sgst, igst_amount: t.igst };
};
const BEFORE = [line('l1', 452, false), line('l2', 657, false)];
const owed = () => r2(S.lines.reduce((t, l) => t + l.total_amount, 0));

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); all(c, test, out); } } return out; };
let dom; let root;
const find = (test) => all(document.body, test);
const button = (word) => find((_p, el) => el.nodeName === 'BUTTON' && el.textContent.includes(word))[0];
const wait = (ms = 60) => calm(() => act(async () => { await new Promise((r) => { setTimeout(r, 4); }); }), ms);
const form = () => find((p, el) => el.nodeName === 'FORM' && p.onSubmit)[0];
const waiting = () => find((p) => p['data-testid'] === 'bill-form-waits')[0];
/** What a plain request meets: the server, no network at all, or no answer in time. */
const net = async () => {
  if (S.net === 'none') throw new TypeError('Failed to fetch');
  if (S.net === 'slow') { await new Promise((r) => { setTimeout(r, 15); }); throw new DOMException('signal is aborted without reason', 'AbortError'); }
  return { ok: true, status: 200 };
};
const notice = () => find((p) => p['data-testid'] === 'saved-gst-settings').map((n) => n.textContent);
const gate = () => { let go; const p = new Promise((r) => { go = r; }); return Object.assign(p, { go }); };

beforeEach(async () => {
  await emptyDevice();
  Object.assign(S, { lines: BEFORE, sent: [], asked: [], wait: {}, fail: new Set(), net: 'up', old: false, profile: SHOP, reload: vi.fn(async () => S.profile), register: null });
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  vi.stubGlobal('fetch', net);
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
});
afterEach(async () => { await act(async () => root.unmount()); await rest(); dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });

/** The two ways into Edit bill: the menu in the Purchases list, and arriving with a bill named (a link, the supplier ledger). */
const ENTRY = { list: '/purchases', named: { pathname: '/purchases', state: { editBillId: 'l1', back: { to: '/away' } } } };
const show = async (entry) => {
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter, Routes, Route } = await import('react-router-dom');
  const { default: Page } = await import('./index.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={[ENTRY[entry]]}><Routes><Route path="/away" element={<i>away</i>} /><Route path="*" element={<Page />} /></Routes></MemoryRouter>); });
  await wait();
  if (entry === 'list') { await act(async () => S.register.onEdit(S.register.bills[0])); await wait(); }
};
const save = async () => { await act(async () => { await props(form()).onSubmit({ preventDefault() {} }); }); await wait(); };
const sentTotal = () => r2(S.sent[0].p_lines.reduce((t, l) => t + l.total_amount, 0));

describe.each(['list', 'named'])('Edit bill, opened from: %s', (entry) => {
  it.each([
    ['whether bill totals hold GST', ['prices_include_gst']],
    ['whether purchase GST is kept', ['tax_rate']],
    ['both questions', ['prices_include_gst', 'tax_rate']],
  ])('the server is slow to answer %s: the form waits, then sends the bill as it was', async (_n, late) => {
    const g = gate(); for (const k of late) S.wait[k] = g;
    await show(entry);
    expect([!!form(), !!waiting()]).toEqual([false, true]);
    await act(async () => g.go()); await wait();
    expect([!!form(), !!waiting()]).toEqual([true, false]);
    await save();
    expect(sentTotal()).toBe(owed());
    expect(S.sent[0].p_lines.map((l) => [l.taxable_amount, l.prices_include_gst])).toEqual([[452, false], [657, false]]);
  });

  it.each([['no profile yet', null], ['a stand-in profile', { currencySymbol: '$' }], ['an old copy, without GST', { id: 'shop', gst_registration_type: 'UNREGISTERED' }]])('%s: the form waits for the shop\'s own', async (_n, now) => {
    const g = gate(); S.profile = now; S.reload = vi.fn(async () => { await g; S.profile = SHOP; S.redraw(); return SHOP; });
    await show(entry);
    expect([!!form(), !!waiting()]).toEqual([false, true]);
    await act(async () => g.go()); await wait();
    await save();
    expect(sentTotal()).toBe(owed());
    expect(S.sent[0].p_lines[0].taxable_amount).toBe(452);
  });

  it('a question that got no answer is asked again, and the person can go back', async () => {
    S.fail.add('prices_include_gst');
    await show(entry);
    expect(form()).toBeUndefined();
    const before = S.asked.length;
    await act(async () => props(button('Try again')).onClick()); await wait();
    expect(S.asked.length).toBeGreaterThan(before);
    expect(form()).toBeUndefined();
    S.fail.clear();
    await act(async () => props(button('Try again')).onClick()); await wait();
    expect(form()).toBeTruthy();
    await save();
    expect(sentTotal()).toBe(owed());
  });

  it('Back from the wait', async () => {
    S.fail.add('prices_include_gst');
    await show(entry);
    await act(async () => props(button('Bills')).onClick()); await wait();
    expect([!!waiting(), document.body.textContent.includes('away')]).toEqual([false, entry === 'named']);
  });
});

it('the shop\'s profile changes while the form is open: the bill still goes out as it was', async () => {
  await show('list');
  await act(async () => { S.profile = { ...SHOP, gst_registration_type: 'UNREGISTERED' }; S.redraw(); }); await wait();
  await save();
  expect(sentTotal()).toBe(owed());
});

it('a shop with no profile row, and a server without the columns, are answers too', async () => {
  S.profile = { currencySymbol: '$' }; S.reload = vi.fn(async () => null); S.old = true;
  await show('list');
  await save();
  expect(sentTotal()).toBe(owed());
});

it.each([['prices with GST', true], ['prices before GST', false]])('a shop with no profile row, %s: the saved totals go out', async (_n, withGst) => {
  S.lines = [line('l1', 452, withGst), line('l2', 657, withGst)];
  S.profile = { currencySymbol: '$' }; S.reload = vi.fn(async () => null);
  await show('list');
  await save();
  expect(S.sent[0].p_lines.map((l) => [l.total_amount, l.tax_rate])).toEqual(S.lines.map((l) => [l.total_amount, undefined]));
});

it('no network: opens on the saved copy and says so; a slow server is waited for', async () => {
  await show('list');
  expect(notice()).toEqual([]);
  await act(async () => root.unmount());
  S.reload = vi.fn(async () => { throw new TypeError('Failed to fetch'); });
  await show('list');
  expect([!!form(), !!waiting()]).toEqual([false, true]);
  S.net = 'none';
  await act(async () => props(button('Try again')).onClick()); await wait();
  expect(notice()).toEqual(['Using this device\'s saved GST settings']);
  await save();
  expect(sentTotal()).toBe(owed());
});

it('desktop: the same wait', async () => {
  vi.stubGlobal('navigator', { ...globalThis.navigator, userAgent: 'Electron', onLine: true });
  const g = gate(); S.wait.prices_include_gst = g;
  await show('named');
  expect([!!form(), !!waiting()]).toEqual([false, true]);
  await act(async () => g.go()); await wait();
  await save();
  expect(sentTotal()).toBe(owed());
});
