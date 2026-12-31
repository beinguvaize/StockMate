import React from 'react';
import { describe, it, expect, vi, beforeAll, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * Collect Payments, mounted with the REAL usePeople over a small pretend
 * server. A client who pays part of what they owe stays in the list with the
 * new balance; the total falls by what was collected and nothing more.
 * Invented names and figures only.
 */
const server = {
  clients: [], payments: [], answer: 'ok', readsFail: false, readGate: null, stamp: 0, gate: null, ids: new Map(),
};
const stamp = () => new Date(Date.UTC(2026, 11, 1) + (server.stamp += 1) * 1000).toISOString();
// As settle_client_payment (20270132): a repeated id writes nothing.
const settle = ({ p_id: pid, p_client_id: id, p_amount: amount }) => {
  if (server.ids.has(pid)) return { duplicate: true, payment_row_amount: server.ids.get(pid) };
  server.ids.set(pid, amount);
  server.payments.push([id, amount]);
  const c = server.clients.find((x) => x.id === id);
  c.outstanding_balance = Math.round((c.outstanding_balance - amount) * 100) / 100;
  c.updated_at = stamp();
  return { payment_row_amount: amount };
};
// One row asked for by its id, from the server itself: slow, failing or offline.
const readRow = (table) => ({
  select: () => ({ eq: () => ({ in: async (_col, [id]) => {
    if (server.readGate) await server.readGate;
    if (server.readsFail) return { data: null, error: Object.assign(new Error('upstream request timeout'), { status: 503 }) };
    const rows = table === 'clients' ? server.clients.map((c) => ({ ...c }))
      : [...server.ids].map(([pid, amount]) => ({ id: pid, amount, deleted_at: null }));
    return { data: rows.filter((r) => r.id === id), error: null };
  } }) }),
});

vi.mock('../lib/supabase', () => ({
  supabase: { from: (table) => readRow(table) },
  restInsert: vi.fn(), restUpdate: vi.fn(),
  restRpc: async (fn, params) => {
    if (fn !== 'settle_client_payment') throw new Error(`unexpected ${fn}`);
    if (server.gate) await server.gate;
    if (server.answer === 'refused') return { data: null, error: Object.assign(new Error('Amount is more than the client owes'), { code: 'P0001', status: 400 }) };
    if (server.answer === 'dropped') { settle(params); return { data: null, error: new TypeError('Failed to fetch') }; }
    // A gateway page with no JSON: restRpc's own fallback sentence, and the status.
    if (server.answer === 'gateway') { settle(params); return { data: null, error: Object.assign(new Error('settle_client_payment failed (504)'), { status: 504 }) }; }
    if (server.answer === 'lost') return { data: null, error: new TypeError('Failed to fetch') };   // never arrived
    if (server.answer === 'resent') settle(params);   // saved, the connection cut, sent again by the browser
    return { data: settle(params), error: null };
  },
}));
// The device's copy, as an offline-first shop reads it: given at once, the
// server read behind it, and a failed read only logged.
const copy = {};
vi.mock('../lib/offline/hookAdapter', () => ({
  readCacheThenRevalidate: async (table, _fetcher, onFresh) => {
    if (table !== 'clients') return [];
    const rows = () => copy.clients.map((c) => ({ ...c }));
    const behind = async () => {
      if (server.readGate) await server.readGate;
      if (server.readsFail) return;
      copy.clients = server.clients.map((c) => ({ ...c }));
      onFresh(rows());
    };
    if (!copy.clients) { copy.clients = server.clients.map((c) => ({ ...c })); return rows(); }
    behind();
    return rows();
  },
  isElectron: () => desktop.on,
  queueFirst: async (op) => { desktop.queue.push(op); return { queued: true, opIds: [1] }; },
  upsertCachedRow: async () => {}, upsertCachedRows: async () => {}, removeCachedRows: async () => {},
  fetchWithCache: async () => [], queueAfterTransportFailure: async () => false, isOfflineError: () => false,
}));
const desktop = { on: false, queue: [] };
vi.mock('../hooks/useFreshness', () => ({
  useFreshness: () => ({ savedCopy: false, updating: false, error: null, savedAt: null, freshIds: [], retry: () => {} }),
  useReadOwner: () => null,
  useReadStatus: () => ({ state: 'ok' }),
}));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: { currencySymbol: '₹' } }) }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { id: 'u1' }, hasPermission: () => true }) }));
vi.mock('react-router-dom', () => ({ useNavigate: () => () => {} }));

let dom; let root; let act; let CashCollection;
beforeAll(async () => {
  globalThis.React = React;
  vi.spyOn(console, 'error').mockImplementation(() => {});
});
const mount = async () => {
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  await act(async () => { root.render(<CashCollection />); });
};
beforeEach(async () => {
  Object.assign(server, {
    payments: [], answer: 'ok', readsFail: false, readGate: null, stamp: 0, gate: null, ids: new Map(),
    clients: [
      { id: 'c1', tenant_id: 't1', name: 'Kaveri Caterers', phone: '9000000001', outstanding_balance: 3000, updated_at: '2026-11-01T00:00:00Z' },
      { id: 'c2', tenant_id: 't1', name: 'Sri Ganesh Stores', outstanding_balance: 860.5, updated_at: '2026-11-02T00:00:00Z' },
      { id: 'c3', tenant_id: 't1', name: 'Paid Up Traders', outstanding_balance: 0, updated_at: '2026-11-03T00:00:00Z' },
    ],
  });
  Object.assign(desktop, { on: false, queue: [] });
  delete copy.clients;
  dom = installMiniDom();
  ({ act } = await import('react'));
  ({ default: CashCollection } = await import('./CashCollection.jsx'));
  await mount();
});
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); });

const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const all = (pred) => walk(dom.document.body, pred);
const text = () => dom.document.body.textContent;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const press = async (el) => act(async () => { await props(el).onClick({ preventDefault() {}, stopPropagation() {} }); });
const button = (starts) => all((n) => n.nodeName === 'BUTTON' && n.textContent.trim().startsWith(starts))[0];
const type = async (id, value) => act(async () => { props(all((n) => n.getAttribute?.('id') === id)[0]).onChange({ target: { value } }); });
const search = async (value) => act(async () => { props(all((n) => n.getAttribute?.('aria-label') === 'Search clients')[0]).onChange({ target: { value } }); });

/** The list row (closed) of a client: the bordered card with the name and a Collect button. */
const row = (name) => all((n) => n.nodeName === 'DIV' && /border-line/.test(n.getAttribute('class') || '') && n.textContent.includes(name)
  && walk(n, (b) => b.nodeName === 'BUTTON' && b.textContent.trim() === 'Collect').length === 1).pop();
const open = async (name) => press(walk(row(name), (b) => b.nodeName === 'BUTTON')[0]);
const pay = async (id, name, amount) => {
  await open(name);
  await type(`amount-${id}`, String(amount));
  await press(button('Record payment'));
  // The server takes a moment: the screen draws while the payment is on its way.
  let answer; server.gate = new Promise((r) => { answer = r; });
  let saving;
  await act(async () => { saving = props(button('Confirm ₹')).onClick(); await Promise.resolve(); });
  await act(async () => { answer(); await saving; });
  server.gate = null;
};
/** "Owes you" at the top of the page: the first balance figure. */
const top = () => /Owes you\s*(₹[\d,.]+)|(₹[\d,.]+)\s*Owes you/.exec(text())?.slice(1).find(Boolean);

describe('Collect Payments: part payments', () => {
  it('a part payment: the client stays with the new balance, the total falls by the amount', async () => {
    expect(top()).toBe('₹3,860.50');
    await pay('c1', 'Kaveri Caterers', 1);
    expect(text()).toContain('Outstanding · 2');
    expect(row('Kaveri Caterers').textContent).toContain('₹2,999');
    expect(row('Kaveri Caterers').textContent).toContain('₹1 collected on this visit');
    expect(row('Sri Ganesh Stores').textContent).not.toContain('collected');
    expect(top()).toBe('₹3,859.50');
    expect(text()).toContain('₹1 from 1 client on this visit');
  });

  it('a full payment: the client leaves, the total falls by exactly that', async () => {
    await pay('c2', 'Sri Ganesh Stores', 860.5);
    expect(text()).toContain('Outstanding · 1');
    expect(row('Sri Ganesh Stores')).toBeUndefined();
    expect(top()).toBe('₹3,000');
    expect(text()).toContain('₹860.50 from 1 client on this visit');
    expect(text()).toContain('Collected on this visit · 1');
  });

  it('two payments from one client in one visit add up, as one client', async () => {
    await pay('c1', 'Kaveri Caterers', 1000);
    await pay('c1', 'Kaveri Caterers', 500);
    expect(server.payments).toEqual([['c1', 1000], ['c1', 500]]);
    expect(row('Kaveri Caterers').textContent).toContain('₹1,500 collected on this visit');
    expect(text()).toContain('₹1,500 from 1 client on this visit');
    expect(top()).toBe('₹2,360.50');
  });

  it('saved, but the list could not be read again: never the balance from before the payment', async () => {
    server.readsFail = true;
    await pay('c1', 'Kaveri Caterers', 1000);
    expect(row('Kaveri Caterers').textContent).toContain('₹2,000');
    expect(top()).toBe('₹2,860.50');
    await pay('c1', 'Kaveri Caterers', 500);
    expect(row('Kaveri Caterers').textContent).toContain('₹1,500');
    // The server's row is in at last, with a bill added elsewhere: it wins.
    server.readsFail = false;
    server.clients[0].outstanding_balance += 700;
    server.clients[0].updated_at = stamp();
    await pay('c2', 'Sri Ganesh Stores', 60.5);
    expect(row('Kaveri Caterers').textContent).toContain('₹2,200');
  });

  it('keeps to the search while it is on, and the total stays the whole shop', async () => {
    await search('kaveri');
    await pay('c1', 'Kaveri Caterers', 1000);
    expect(text()).toContain('Outstanding · 1');
    expect(row('Kaveri Caterers').textContent).toContain('₹2,000');
    expect(row('Sri Ganesh Stores')).toBeUndefined();
    expect(top()).toBe('₹2,860.50');
  });

  it('opening the page again shows the new balance and a new visit', async () => {
    await pay('c1', 'Kaveri Caterers', 1000);
    await act(async () => root.unmount());
    await mount();
    expect(row('Kaveri Caterers').textContent).toContain('₹2,000');
    expect(text()).toContain('₹0 from 0 clients on this visit');
    expect(text()).not.toContain('collected on this visit');
  });

  it('desktop, waiting to be sent: the balance falls once, and stays down when old rows come back', async () => {
    desktop.on = true;
    await pay('c1', 'Kaveri Caterers', 1000);
    expect(row('Kaveri Caterers').textContent).toContain('₹2,000');
    await pay('c1', 'Kaveri Caterers', 500);
    expect(desktop.queue).toHaveLength(2);
    expect(row('Kaveri Caterers').textContent).toContain('₹1,500');
    expect(top()).toBe('₹2,360.50');
  });
});

describe('Collect Payments: a payment that did not go through, or might have', () => {
  it('refused: the form stays with the amount and the reason, no figure moves', async () => {
    server.answer = 'refused';
    await pay('c1', 'Kaveri Caterers', 1000);
    expect(text()).toContain('Not saved');
    expect(text()).toContain('Amount is more than the client owes');
    expect(props(all((n) => n.getAttribute?.('id') === 'amount-c1')[0]).value).toBe('1000');
    expect(top()).toBe('₹3,860.50');
    expect(text()).toContain('₹0 from 0 clients on this visit');
  });

  for (const answer of ['dropped', 'gateway']) {
    it(`unconfirmed (${answer}): never "Not saved", and no second payment until checked`, async () => {
      server.answer = answer;
      await pay('c1', 'Kaveri Caterers', 1000);
      expect(text()).toContain("Couldn't confirm this payment");
      expect(text()).not.toContain('Not saved');
      expect(props(button('Record payment')).disabled).toBe(true);
      // Closed and opened again: still unconfirmed, still no second payment.
      await press(button('Cancel'));
      expect(row('Kaveri Caterers').textContent).toContain('₹2,000');   // read again on closing
      await open('Kaveri Caterers');
      expect(text()).toContain("Couldn't confirm this payment");
      expect(props(button('Record payment')).disabled).toBe(true);
      await press(button('Check again'));
      expect(text()).toContain('Kaveri Caterers: Payment found: ₹1,000 was saved. Balance now ₹2,000.');
      expect(row('Kaveri Caterers').textContent).toContain('₹2,000');
      expect(row('Kaveri Caterers').textContent).toContain('₹1,000 collected on this visit');
      expect(top()).toBe('₹2,860.50');
      await open('Kaveri Caterers');
      expect(text()).not.toContain("Couldn't confirm this payment");
      expect(server.payments).toHaveLength(1);
    });
  }

  it('the list and the form stay on screen while the payment is being saved', async () => {
    let done; server.gate = new Promise((r) => { done = r; });
    await open('Kaveri Caterers');
    await type('amount-c1', '1000');
    await press(button('Record payment'));
    let saving;
    await act(async () => { saving = props(button('Confirm ₹')).onClick(); await Promise.resolve(); });
    expect(text()).toContain('Recording…');
    expect(text()).toContain('Sri Ganesh Stores');
    await act(async () => { done(); await saving; });
    expect(row('Kaveri Caterers').textContent).toContain('₹2,000');
  });
});

describe('Collect Payments: "Check again" asks the server and waits', () => {
  const inDoubt = async (answer = 'dropped') => {
    server.answer = answer;
    await pay('c1', 'Kaveri Caterers', 1000);
    server.answer = 'ok';
    expect(props(button('Record payment')).disabled).toBe(true);
  };
  const confirm = async () => { await press(button('Record payment')); await press(button('Confirm ₹')); };

  it('slow read: the block stays until the answer is in, then the payment is found', async () => {
    await inDoubt();
    let land; server.readGate = new Promise((r) => { land = r; });
    let checking;
    await act(async () => { checking = props(button('Check again')).onClick(); await Promise.resolve(); });
    expect(text()).toContain('Checking with the server');
    expect(text()).toContain("Couldn't confirm this payment");
    expect(props(button('Record payment')).disabled).toBe(true);
    await act(async () => { land(); await checking; });
    expect(text()).toContain('Payment found: ₹1,000 was saved. Balance now ₹2,000.');
    expect(server.payments).toEqual([['c1', 1000]]);
  });

  it('failed read: says the check failed, and the block stays', async () => {
    await inDoubt();
    server.readsFail = true;
    await press(button('Check again'));
    expect(text()).toContain('The check failed');
    expect(text()).toContain("Couldn't confirm this payment");
    expect(props(button('Record payment')).disabled).toBe(true);
    server.readsFail = false;
    await press(button('Check again'));
    expect(text()).toContain('Payment found: ₹1,000 was saved');
  });

  it('not found: says so, keeps the amount, and the next try carries the same id', async () => {
    await inDoubt('lost');
    await press(button('Check again'));
    expect(text()).toContain('No payment found, so it was not saved. Balance now ₹3,000. You can try again.');
    expect(props(all((n) => n.getAttribute?.('id') === 'amount-c1')[0]).value).toBe('1000');
    // It lands after the check after all: the retry is recognised, not paid twice.
    const [kept] = [...Array(window.localStorage.length)].map((_, i) => JSON.parse(window.localStorage.getItem(window.localStorage.key(i))));
    settle({ p_id: kept.id, p_client_id: 'c1', p_amount: 1000 });
    await confirm();
    expect(server.payments).toEqual([['c1', 1000]]);
    expect(text()).toContain('already been saved by the earlier try');
    expect(text()).toContain('If this was a second payment, record it again now.');
    expect(row('Kaveri Caterers').textContent).toContain('₹2,000');
    expect(top()).toBe('₹2,860.50');
    await pay('c1', 'Kaveri Caterers', 1000);                 // a new payment is a new id
    expect(server.payments).toHaveLength(2);
  });

  it('the earlier try had saved another amount: this one is refused, with the reason', async () => {
    await inDoubt('lost');
    await press(button('Check again'));
    const kept = JSON.parse(window.localStorage.getItem(window.localStorage.key(0)));
    settle({ p_id: kept.id, p_client_id: 'c1', p_amount: 1000 });
    await type('amount-c1', '700');
    await confirm();
    expect(server.payments).toEqual([['c1', 1000]]);
    expect(text()).toContain('The earlier payment of 1000 had already been saved, so this one was not recorded. If this was a second payment, record it again now.');
    await confirm();
    expect(server.payments).toEqual([['c1', 1000], ['c1', 700]]);
  });

  it('not found, then another amount which the browser sent twice: it is recorded, nothing to record again', async () => {
    await inDoubt('lost');
    await press(button('Check again'));
    await type('amount-c1', '700');
    server.answer = 'resent';
    await confirm();
    expect(server.payments).toEqual([['c1', 700]]);
    expect(text()).not.toMatch(/not recorded|already been saved|record it again/);
    expect(row('Kaveri Caterers').textContent).toContain('₹2,300');
    expect(row('Kaveri Caterers').textContent).toContain('₹700 collected on this visit');
  });

  it('two amounts lost under one id, the first was saved: the last one is not called recorded', async () => {
    await inDoubt('lost');
    await press(button('Check again'));
    const kept = () => JSON.parse(window.localStorage.getItem(window.localStorage.key(0)));
    await type('amount-c1', '700');
    server.answer = 'lost';
    await confirm();
    await press(button('Check again'));
    settle({ p_id: kept().id, p_client_id: 'c1', p_amount: 1000 });
    server.answer = 'ok';
    await type('amount-c1', '1000');
    await confirm();
    expect(server.payments).toEqual([['c1', 1000]]);
    expect(text()).toContain('The earlier payment of 1000 had already been saved, so this one was not recorded. If this was a second payment, record it again now.');
  });

  it('leaving the page does not forget it', async () => {
    await inDoubt();
    await act(async () => root.unmount());
    await mount();
    await open('Kaveri Caterers');
    expect(text()).toContain("Couldn't confirm this payment");
    expect(props(button('Record payment')).disabled).toBe(true);
    await press(button('Check again'));
    expect(text()).toContain('Payment found');
  });

  it('saved but the balance could not be read: it is asked for again when the tab is back', async () => {
    server.readsFail = true;
    await pay('c1', 'Kaveri Caterers', 1000);
    expect(row('Kaveri Caterers').textContent).toContain('₹2,000');
    server.clients[0].outstanding_balance += 700;             // a bill made elsewhere
    server.clients[0].updated_at = stamp();
    server.readsFail = false;
    await act(async () => { window.dispatchEvent(new Event('online')); });
    expect(row('Kaveri Caterers').textContent).toContain('₹2,700');
  });

  it('the words under the amount match the rule: any amount up to the balance', async () => {
    await open('Kaveri Caterers');
    await type('amount-c1', '0.5');
    expect(text()).toContain('Any amount up to ₹3,000');
    expect(props(button('Record payment')).disabled).toBeFalsy();
  });
});

describe('Collect Payments: the other clients after a payment', () => {
  it('money taken on another device shows after a payment here', async () => {
    // Another device takes 800 from the second client; this page has not heard.
    server.clients[1].outstanding_balance = 60.5;
    server.clients[1].updated_at = stamp();
    await pay('c1', 'Kaveri Caterers', 1000);
    expect(row('Kaveri Caterers').textContent).toContain('₹2,000');
    expect(row('Sri Ganesh Stores').textContent).toContain('₹60.50');
    expect(top()).toBe('₹2,060.50');
  });

  it('and after "Check again" found the payment', async () => {
    server.answer = 'dropped';
    await pay('c1', 'Kaveri Caterers', 1000);
    server.answer = 'ok';
    server.clients[1].outstanding_balance = 60.5;
    server.clients[1].updated_at = stamp();
    await press(button('Check again'));
    expect(top()).toBe('₹2,060.50');
  });

  it('a balance that could not be read is asked for again after 20 seconds, on its own', async () => {
    vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
    try {
      server.readsFail = true;
      await pay('c1', 'Kaveri Caterers', 1000);
      server.clients[0].outstanding_balance += 700;             // a bill made elsewhere
      server.clients[0].updated_at = stamp();
      await act(async () => { await vi.advanceTimersByTimeAsync(20_000); });   // still down: asked, and again later
      server.readsFail = false;
      await act(async () => { await vi.advanceTimersByTimeAsync(19_000); });
      expect(row('Kaveri Caterers').textContent).toContain('₹2,000');
      await act(async () => { await vi.advanceTimersByTimeAsync(1_500); });
      expect(row('Kaveri Caterers').textContent).toContain('₹2,700');
    } finally { vi.useRealTimers(); }
  });
});

describe('Collect Payments: a payment in doubt is known to the whole device', () => {
  const lost = { id: 'other-tab', amount: 1000, method: 'CASH', date: '2026-12-01', error: Object.assign(new Error('x failed (504)'), { status: 504 }) };
  /** The same module, loaded a second time: another tab, with a session store of its own. */
  const otherTab = async () => {
    vi.resetModules();
    const own = await import('../lib/unsurePayments');
    const apart = (fn) => (...args) => { fn(...args); window.sessionStorage.clear(); };
    return { keepPending: apart(own.keepPending), clearPending: apart(own.clearPending) };
  };
  const heldFor = async () => {
    await open('Kaveri Caterers');
    expect(text()).toContain("Couldn't confirm this payment");
    expect(props(button('Record payment')).disabled).toBe(true);
  };

  it('a real reload: the page starts from nothing but the stored entry, and still holds', async () => {
    server.answer = 'dropped';
    await pay('c1', 'Kaveri Caterers', 1000);
    server.answer = 'ok';
    await act(async () => root.unmount());
    vi.resetModules();                                        // every module's memory is gone
    ({ act } = await import('react'));
    ({ default: CashCollection } = await import('./CashCollection.jsx'));
    await mount();
    await heldFor();
    await press(button('Check again'));
    expect(text()).toContain('Payment found: ₹1,000 was saved');
    expect(server.payments).toHaveLength(1);
  });

  it('left by another tab before the form opens: held from the start', async () => {
    (await otherTab()).keepPending('t1', 'c1', lost);
    await heldFor();
  });

  it('left by another tab while the form is open: nothing is sent', async () => {
    const tab = await otherTab();
    await open('Kaveri Caterers');
    await type('amount-c1', '1000');
    await press(button('Record payment'));
    tab.keepPending('t1', 'c1', lost);
    await press(button('Confirm ₹'));
    expect(server.payments).toEqual([]);
    expect(text()).toContain("Couldn't confirm this payment");
    expect(props(button('Record payment')).disabled).toBe(true);
  });

  it('settled by the other tab: this one is free again', async () => {
    server.answer = 'lost';
    await pay('c1', 'Kaveri Caterers', 1000);
    server.answer = 'ok';
    await press(button('Cancel'));
    const { id } = JSON.parse(window.localStorage.getItem('sm:unsure-payment:t1:c1'));
    (await otherTab()).clearPending('t1', 'c1', id);
    await pay('c1', 'Kaveri Caterers', 1000);
    expect(server.payments).toEqual([['c1', 1000]]);
  });

  it('months old: still held until it is checked', async () => {
    (await otherTab()).keepPending('t1', 'c1', lost);
    const now = Date.now();
    vi.spyOn(Date, 'now').mockReturnValue(now + 200 * 24 * 3600 * 1000);
    try { await heldFor(); } finally { Date.now.mockRestore(); }
  });

  it('the device refuses to store it: this tab still holds', async () => {
    const real = window.localStorage.setItem;
    window.localStorage.setItem = () => { throw new Error('QuotaExceededError'); };
    server.answer = 'lost';
    await pay('c1', 'Kaveri Caterers', 1000);
    window.localStorage.setItem = real;
    await press(button('Cancel'));
    await heldFor();
  });

  it('desktop: the same payment tried again keeps its id, another amount gets a new one', async () => {
    const { keepPending } = await import('../lib/unsurePayments');
    const { todayISOInAppTZ } = await import('../lib/utils');
    const checked = { ...lost, date: todayISOInAppTZ(), checked: true };
    desktop.on = true;
    keepPending('t1', 'c1', checked);
    await pay('c1', 'Kaveri Caterers', 1000);
    keepPending('t1', 'c1', checked);
    await pay('c1', 'Kaveri Caterers', 700);
    const ids = desktop.queue.map((q) => [q.payload.p_id, q.payload.p_amount]);
    expect(ids[0]).toEqual(['other-tab', 1000]);
    expect(ids[1][1]).toBe(700);
    expect(ids[1][0]).toBeTruthy();
    expect(ids[1][0]).not.toBe('other-tab');
  });
});

describe('Collect Payments: a payment on its way, before any answer', () => {
  const stored = () => JSON.parse(window.localStorage.getItem('sm:unsure-payment:t1:c1'));
  /** Pressed Confirm; the server has not answered. `answer()` lets it. */
  const sendAndWait = async (amount = 1000) => {
    await open('Kaveri Caterers');
    await type('amount-c1', String(amount));
    await press(button('Record payment'));
    let go; server.gate = new Promise((r) => { go = r; });
    let saving;
    await act(async () => { saving = props(button('Confirm ₹')).onClick(); await Promise.resolve(); });
    return async () => { await act(async () => { go(); await saving; }); server.gate = null; };
  };
  /** The tab is reloaded: nothing left but what the device stored. */
  const reload = async () => {
    await act(async () => root.unmount());
    vi.resetModules();
    ({ act } = await import('react'));
    ({ default: CashCollection } = await import('./CashCollection.jsx'));
    await mount();
  };
  const held = () => {
    expect(text()).toContain("Couldn't confirm this payment");
    expect(text()).toContain('was sent and has no answer yet');
    expect(props(button('Record payment')).disabled).toBe(true);
  };

  it('another tab sees it before the answer; this tab does not doubt itself; the answer clears it', async () => {
    const answer = await sendAndWait();
    expect(server.payments).toEqual([]);
    vi.resetModules();
    const other = await import('../lib/unsurePayments');
    expect(other.unsurePayment('t1', 'c1')).toBeTruthy();
    expect(other.unsurePayment('t1', 'c2')).toBe(null);
    expect(text()).toContain('Recording…');
    expect(text()).not.toContain("Couldn't confirm");
    await answer();
    expect([...server.ids.keys()]).toHaveLength(1);
    expect(stored()).toBe(null);
  });

  it('a refusal clears it: the next payment goes', async () => {
    server.answer = 'refused';
    await pay('c1', 'Kaveri Caterers', 1000);
    expect(stored()).toBe(null);
    server.answer = 'ok';
    await press(button('Record payment'));
    await press(button('Confirm ₹'));
    expect(server.payments).toEqual([['c1', 1000]]);
  });

  it('a refused retry keeps the id of the try that was never found', async () => {
    server.answer = 'lost';
    await pay('c1', 'Kaveri Caterers', 1000);
    await press(button('Check again'));
    const { id } = stored();
    server.answer = 'refused';
    await press(button('Record payment'));
    await press(button('Confirm ₹'));
    expect(stored()).toMatchObject({ id, checked: true });
    settle({ p_id: id, p_client_id: 'c1', p_amount: 1000 });   // the first try lands after all
    server.answer = 'ok';
    await press(button('Record payment'));
    await press(button('Confirm ₹'));
    expect(server.payments).toEqual([['c1', 1000]]);
  });

  it('a refusal here leaves alone what another tab has sent since', async () => {
    server.answer = 'refused';
    const answer = await sendAndWait();
    const theirs = { ...stored(), at: stored().at + 5, amount: 400 };
    window.localStorage.setItem('sm:unsure-payment:t1:c1', JSON.stringify(theirs));
    await answer();
    expect(stored()).toEqual(theirs);
  });

  it('reloaded before the answer: held; not there yet is not "not saved"; found once it lands', async () => {
    await sendAndWait();
    const { id } = stored();
    await reload();
    await open('Kaveri Caterers');
    held();
    await press(button('Check again'));
    expect(text()).toContain('It may still be on its way');
    expect(text()).not.toContain('No payment found');
    held();
    settle({ p_id: id, p_client_id: 'c1', p_amount: 1000 });
    await press(button('Check again'));
    expect(text()).toContain('Payment found: ₹1,000 was saved. Balance now ₹2,000.');
    expect(stored()).toBe(null);
  });

  it('reloaded, and half a minute later it is still not there: it can be sent again, with the same id', async () => {
    await sendAndWait();
    const { id, at } = stored();
    await reload();
    server.gate = null;
    await open('Kaveri Caterers');
    const clock = vi.spyOn(Date, 'now').mockReturnValue(at + 31_000);
    await press(button('Check again'));
    clock.mockRestore();
    expect(text()).toContain('No payment found');
    await type('amount-c1', '1000');
    await press(button('Record payment'));
    await press(button('Confirm ₹'));
    expect([...server.ids.keys()]).toEqual([id]);
  });

  it('answered in its own tab while this one is asking: looked for once more, and found', async () => {
    const { keepSending, clearPending } = await import('../lib/unsurePayments');
    const { checkPayment } = await import('../lib/clientPaymentCheck');
    keepSending('t1', 'c1', { id: 'p1', amount: 1000, method: 'CASH', date: '2026-12-01' });
    let asked = 0;
    const client = { from: (table) => ({ select: () => ({ eq: () => ({ in: async () => {
      if (table === 'clients') return { data: [{ id: 'c1', outstanding_balance: 2000 }], error: null };
      asked += 1;
      if (asked > 1) return { data: [{ id: 'p1', amount: 1000, deleted_at: null }], error: null };
      clearPending('t1', 'c1', 'p1');                         // saved just after this read
      return { data: [], error: null };
    } }) }) }) };
    expect(await checkPayment(client, 't1', 'c1')).toMatchObject({ state: 'found', amount: 1000 });
    expect(stored()).toBe(null);
  });

  it('gone to Clients and back before the answer: held; saved meanwhile, "Check again" finds it', async () => {
    const answer = await sendAndWait();
    await act(async () => root.unmount());
    await mount();                                            // same tab, nothing reloaded
    await open('Kaveri Caterers');
    held();
    await answer();                                           // the page left behind hears it, and clears the entry
    expect(stored()).toBe(null);
    await press(button('Check again'));
    expect(text()).toContain('Payment found: ₹1,000 was saved. Balance now ₹2,000.');
    expect(text()).not.toContain('No payment found');
    expect(server.payments).toEqual([['c1', 1000]]);
  });

  it('held here, saved in the other tab: "Check again" still asks for that payment', async () => {
    vi.resetModules();
    const other = await import('../lib/unsurePayments');
    const sent = { id: 'theirs', amount: 1000, method: 'CASH', date: '2026-12-01' };
    other.keepSending('t1', 'c1', sent);
    await open('Kaveri Caterers');
    held();
    settle({ p_id: 'theirs', p_client_id: 'c1', p_amount: 1000 });
    other.clearPending('t1', 'c1', 'theirs');
    await press(button('Check again'));
    expect(text()).toContain('Payment found: ₹1,000 was saved. Balance now ₹2,000.');
  });

  it('a success clears its own payment only, not the doubt another tab has stored', async () => {
    const answer = await sendAndWait();
    const theirs = { id: 'theirs', amount: 400, method: 'CASH', date: '2026-12-01', error: { name: 'TypeError', message: 'Failed to fetch' } };
    window.localStorage.setItem('sm:unsure-payment:t1:c1', JSON.stringify(theirs));
    await answer();
    expect(server.payments).toEqual([['c1', 1000]]);
    expect(stored()).toEqual(theirs);
    await open('Kaveri Caterers');
    expect(text()).toContain("Couldn't confirm this payment");
  });

  it("another shop's payment does not hold this one, even for the same client id", async () => {
    const { keepPending, unsurePayment } = await import('../lib/unsurePayments');
    keepPending('shop-a', 'c1', { id: 'a1', amount: 1000, method: 'CASH', date: '2026-12-01', error: new TypeError('Failed to fetch') });
    expect(unsurePayment('shop-a', 'c1')).toBeTruthy();
    await pay('c1', 'Kaveri Caterers', 1000);
    expect(server.payments).toEqual([['c1', 1000]]);
    expect(unsurePayment('shop-a', 'c1')).toBeTruthy();       // and paying here does not settle it there
  });
});
