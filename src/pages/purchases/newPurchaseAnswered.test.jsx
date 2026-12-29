import 'fake-indexeddb/auto';
import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';
import { calm, emptyDevice, rest, tracked } from '../../test/calm';

/**
 * New purchase reads the shop's GST settings once, when it opens: whether prices hold GST,
 * and what the server keeps. It opens only when the server has answered, so 118 typed at 18%
 * is owed as 118 in one shop and 139.24 in another, however slow the answers are. With no
 * connection it opens on what this device knows. The real page, hook and form.
 */
globalThis.React = React;
const S = vi.hoisted(() => ({}));
const GST = ['tax_rate', 'prices_include_gst'];
vi.mock('../../lib/supabase', () => {
  const from = (table) => {
    const q = { cols: '', one: false };
    const run = async () => {
      if (table === 'purchases' && GST.includes(q.cols)) { await S.wait[q.cols]; return { data: null, error: S.down ? { message: 'TypeError: Failed to fetch' } : null }; }
      return { data: q.one ? null : [], error: null };
    };
    const chain = new Proxy(() => chain, { get: (_t, k) => {
      if (k === 'then') return (ok, no) => (GST.includes(q.cols) ? run() : tracked(run)).then(ok, no);
      if (k === 'select') return (cols) => { q.cols = cols; return chain; };
      if (k === 'maybeSingle') return () => { q.one = true; return chain; };
      return () => chain;
    } });
    return chain;
  };
  const channel = () => { const c = { on: () => c, subscribe: () => c }; return c; };
  return { supabase: { from, channel, removeChannel() {}, rpc: async () => ({ data: null, error: null }) }, restInsert: vi.fn(), restUpdate: vi.fn(),
    restRpc: async (fn, p) => { if (fn === 'process_purchase') S.sent.push(p); return { data: null, error: null }; } };
});
vi.mock('../../lib/offline/mode.js', async (o) => ({ ...(await o()), localFirstEnabled: () => false, outboxEnabled: () => false }));
// Desktop puts the purchase in its queue first: what it is handed is what is sent later.
vi.mock('../../lib/offline/hookAdapter', async (o) => ({ ...(await o()), isElectron: () => S.desktop, queueFirst: async (op) => { S.sent.push([op].flat()[0].payload); return { queued: true, stop: null }; } }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => { [, S.redraw] = React.useReducer((x) => x + 1, 0); return { currentTenantId: 't1', businessProfile: S.profile, reloadBusinessProfile: S.reload }; } }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {}, removeNotification() {} }) }));
vi.mock('../../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [] }), accountForMethod: () => null }));
const INWARD = { data: null, loading: false, refetch() {} };
vi.mock('../../components/reports/useGstr3bOutward', () => ({ useGstr3bInward: () => INWARD }));
const ITEMS = [{ id: 'p1', name: 'Item', unit: 'PCS', stock: 1, barcode: '111', taxRate: 18, gst_rate: 18 }];
vi.mock('../../hooks/useInventory', () => ({ useInventory: () => ({ products: ITEMS, inventoryLocations: [], loading: false }) }));
vi.mock('../../lib/realtime', () => ({ realtimeEnabled: () => false }));
vi.mock('../../hooks/useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('./components/BillRegister', () => ({ default: () => null }));
const SUPPLIERS = [{ id: 'sup', name: 'Supplier', gstin: '32AAAAA0000A1Z5' }];
vi.mock('../../hooks/usePeople', () => ({ usePeople: () => ({ suppliers: SUPPLIERS, loading: false }) }));

const shop = (tax_mode) => ({ id: 'shop', gst_no: '32CCCCC2222C1Z7', state: 'Kerala', tax_mode });
// What 118 typed at 18% must be sent as: total, taxable, GST, "the price holds the GST".
const RIGHT = { INCLUSIVE: [118, 100, 18, true], EXCLUSIVE: [139.24, 118, 21.24, false] };

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); all(c, test, out); } } return out; };
let dom; let root;
const find = (test) => all(document.body, test);
const button = (word) => find((_p, el) => el.nodeName === 'BUTTON' && el.textContent.includes(word))[0];
const wait = (ms = 60) => calm(() => act(async () => { await new Promise((r) => { setTimeout(r, 4); }); }), ms);
const form = () => find((p, el) => el.nodeName === 'FORM' && p.onSubmit)[0];
const waiting = () => find((p) => p['data-testid'] === 'bill-form-waits')[0];
const gate = () => { let go; const p = new Promise((r) => { go = r; }); return Object.assign(p, { go }); };
const type = (test, value) => act(async () => props(find(test)[0]).onChange({ target: { value } }));

beforeEach(async () => {
  await emptyDevice();
  Object.assign(S, { sent: [], wait: {}, down: false, desktop: false, server: shop('EXCLUSIVE'), profile: null, late: null });
  S.reload = vi.fn(async () => { await S.late; if (S.down) throw new TypeError('Failed to fetch'); if (S.server) { S.profile = S.server; S.redraw(); } return S.server; });
  dom = installMiniDom(); window.localStorage.clear(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
});
const close = async () => { await act(async () => root?.unmount()); root = null; };
afterEach(async () => { await close(); await rest(); dom.cleanup(); vi.unstubAllGlobals(); vi.restoreAllMocks(); });

/** The ways in: the button, "Add purchase" (?new=1), and Reorder from Stock or a sale (?reorder=). */
const ENTRY = { button: '/purchases', link: '/purchases?new=1', reorder: '/purchases?reorder=p1' };
const show = async (entry = 'link') => {
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter } = await import('react-router-dom');
  const { default: Page } = await import('./index.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter initialEntries={[ENTRY[entry]]}><Page /></MemoryRouter>); });
  await wait();
  if (entry === 'button') { await act(async () => props(button('New purchase')).onClick()); await wait(); }
};
const buy = async () => {
  await type((p) => p.id === 'pf-supplier', 'sup');
  if (!document.body.textContent.includes('Stock 1')) {
    await act(async () => props(find((p) => p['aria-label'] === 'Barcode')[0]).onBlur({ target: { value: '111' } }));
  }
  await type((p) => p['aria-label'] === 'Quantity', '1');
  if (find((p) => p['aria-label'] === 'GST rate, percent').length) await type((p) => p['aria-label'] === 'GST rate, percent', '18');
  await type((p) => p['aria-label'] === 'Line total', '118');
  await act(async () => { await props(form()).onSubmit({ preventDefault() {} }); }); await wait();
};
const sent = () => S.sent.map((p) => [p.p_total_amount, p.p_taxable_amount, p.p_cgst_amount == null ? undefined : p.p_cgst_amount + p.p_sgst_amount, p.p_prices_include_gst]);
const opensAfter = async (g) => {
  expect([!!form(), !!waiting()]).toEqual([false, true]);
  await act(async () => g.go()); await wait();
  expect([!!form(), !!waiting()]).toEqual([true, false]);
};

describe.each(['button', 'link', 'reorder'])('New purchase, opened from: %s', (entry) => {
  it.each(['INCLUSIVE', 'EXCLUSIVE'])('%s: any answer late, the bill is sent right', async (mode) => {
    for (const late of [['prices_include_gst'], ['tax_rate'], GST]) {
      S.server = shop(mode); S.profile = S.server; S.sent = []; S.wait = {};
      const g = gate(); for (const k of late) S.wait[k] = g;
      await show(entry); await opensAfter(g); await buy();
      expect(sent()).toEqual([RIGHT[mode]]);
      await close();
    }
  });

  it.each([
    ['no profile', null, 'INCLUSIVE'], ['a stand-in', { currencySymbol: '$' }, 'INCLUSIVE'],
    ['the other setting', shop('EXCLUSIVE'), 'INCLUSIVE'], ['the other setting', shop('INCLUSIVE'), 'EXCLUSIVE'],
  ])('this device starts with %s (%o), the shop is %s: the shop\'s own counts', async (_n, copy, mode) => {
    S.server = shop(mode); S.profile = copy; S.late = gate();
    await show(entry); await opensAfter(S.late); await buy();
    expect(sent()).toEqual([RIGHT[mode]]);
  });
});

it('desktop: the same wait, and the queue is handed the right bill', async () => {
  S.desktop = true; const g = gate(); S.wait.prices_include_gst = g;
  await show('link'); await opensAfter(g); await buy();
  expect(sent()).toEqual([RIGHT.EXCLUSIVE]);
});

describe.each([false, true])('no connection (desktop: %s)', (desktop) => {
  it('opens on what this device knows, with the GST', async () => {
    S.desktop = desktop; S.profile = S.server;
    await show(); await close();                 // once with a connection
    S.down = true;
    await show(); await buy();
    expect(sent()).toEqual([RIGHT.EXCLUSIVE]);
  });
  it('the browser says offline: it does not wait for a read that never ends', async () => {
    S.desktop = desktop; S.profile = S.server;
    await show(); await close();
    vi.stubGlobal('navigator', { ...globalThis.navigator, onLine: false });
    S.late = new Promise(() => {}); for (const k of GST) S.wait[k] = S.late;
    await show(); await buy();
    expect(sent()).toEqual([RIGHT.EXCLUSIVE]);
  });
  it('never answered here before: it waits, and the person can go back', async () => {
    S.desktop = desktop; S.profile = S.server; S.down = true;
    await show();
    expect([!!form(), !!waiting()]).toEqual([false, true]);
    await act(async () => props(button('Bills')).onClick()); await wait();
    expect([!!waiting(), !!button('New purchase')]).toEqual([false, true]);
  });
});

it('a shop with no profile row: opens without GST', async () => {
  S.server = null; S.profile = { currencySymbol: '$' };
  await show(); await buy();
  expect(sent().map((x) => x.slice(0, 3))).toEqual([[118, undefined, undefined]]);
});

it('the settings change while the page is open: the bill keeps what it opened with', async () => {
  S.server = shop('INCLUSIVE');
  await show();
  await act(async () => { S.profile = { ...shop('INCLUSIVE'), gst_registration_type: 'UNREGISTERED' }; S.redraw(); }); await wait();
  await buy();
  expect(sent()).toEqual([RIGHT.INCLUSIVE]);
});
