import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { MemoryRouter } from 'react-router-dom';
import { installMiniDom } from '../test/miniDom.js';
import { shiftDay } from '../lib/dayBookView';
import { todayISOInAppTZ } from '../lib/utils';

/**
 * Changing the date must not take the date box or the arrows away: a browser
 * reports a change after each typed part of a date, and a pressed button keeps
 * the focus only while it stays the same element.
 */
const held = [];
const builder = (table) => {
  const q = { eq: {}, lt: {} };
  const answer = () => {
    if (table === 'day_book') return { data: [] };
    const date = q.eq.date;
    const row = table === 'expenses'
      ? [{ id: `e@${date}`, tenant_id: 't1', date, amount: 1, category: `spent ${date}`, payment_method: 'CASH' }]
      : [];
    return new Promise((resolve) => held.push(() => resolve({ data: row })));
  };
  const b = new Proxy({}, {
    get: (_, op) => {
      if (op === 'then') return (ok, no) => Promise.resolve(answer()).then(ok, no);
      return (col, val) => { if (q[op]) q[op][col] = val; return b; };
    },
  });
  return b;
};
vi.mock('../lib/supabase', () => ({ supabase: { from: (t) => builder(t) } }));
vi.mock('../lib/offline/hookAdapter', () => ({ fetchWithCache: async (_, run) => ({ ...(await run()), error: null }) }));
vi.mock('../hooks/useRefetchOnFocus', () => ({ default: () => {} }));
vi.mock('../hooks/usePageRead', () => ({ usePageRead: () => {} }));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ hasPermission: () => true, currentUser: { id: 'u1' } }) }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', businessProfile: { currencySymbol: '₹' } }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification() {} }) }));
vi.mock('../hooks/useInventory', () => ({ useInventory: () => ({ inventoryLocations: [] }) }));
vi.mock('../hooks/useAccounts', () => ({ useAccounts: () => ({ accounts: [], addTxn: async () => ({}) }), accountForMethod: () => null }));
vi.mock('../components/daybook/BankReconciliation', () => ({ default: () => null }));

globalThis.React = React;

const today = todayISOInAppTZ();
let dom; let root; let act;

const all = (el, test, out = []) => {
  if (el.nodeType === 1 && test(el)) out.push(el);
  for (const c of el.childNodes) all(c, test, out);
  return out;
};
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const dateBox = () => all(dom.container, (e) => props(e)?.['aria-label'] === 'Day')[0];
const previous = () => all(dom.container, (e) => props(e)?.['aria-label'] === 'Previous day')[0];
const settle = () => act(async () => { await new Promise((r) => setTimeout(r, 0)); });
const answerAll = async () => {
  for (let i = 0; i < 3; i++) {
    const now = held.splice(0);
    await act(async () => { now.forEach((f) => f()); });
    await settle();
  }
};
const type = async (value) => {
  await act(async () => { props(dateBox()).onChange({ target: { value } }); });
  await settle();
};
const press = async (button) => { await act(async () => { props(button).onClick({}); }); await settle(); };
const text = () => dom.container.textContent;

beforeEach(async () => {
  held.length = 0;
  vi.spyOn(console, 'error').mockImplementation(() => {});
  dom = installMiniDom();
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  const { default: DayBook } = await import('./DayBook.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<MemoryRouter><DayBook /></MemoryRouter>); });
  await settle();
  await answerAll();
});
afterEach(async () => { await act(async () => { root.unmount(); }); dom.cleanup(); vi.restoreAllMocks(); });

describe('the page head while another day is read', () => {
  it('keeps the same date box through a date typed in parts', async () => {
    const box = dateBox();
    for (const v of ['0002-11-30', '0020-11-30', '0202-11-30', '2026-11-02', '2026-11-30']) {
      await type(v);
      expect(dateBox()).toBe(box);
      expect(props(box).value).toBe(v);
    }
    await answerAll();
    expect(text()).toContain('spent 2026-11-30');
    expect(text()).not.toContain('spent 2026-11-02');
  });

  it('takes three presses in a row on the same Previous day button', async () => {
    const button = previous();
    for (let i = 0; i < 3; i++) {
      await press(button);
      expect(previous()).toBe(button);
    }
    expect(props(dateBox()).value).toBe(shiftDay(today, -3));
  });

  it('five quick steps back end on the fifth day without waiting', async () => {
    const button = previous();
    for (let i = 0; i < 5; i++) await press(button);
    const fifth = shiftDay(today, -5);
    expect(props(dateBox()).value).toBe(fifth);
    expect(text()).not.toContain('Transaction Log');   // still being read
    await answerAll();
    expect(text()).toContain(`spent ${fifth}`);
    expect(text()).not.toContain(`spent ${shiftDay(today, -4)}`);
  });
});
