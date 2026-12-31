import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../../test/miniDom';

globalThis.React = React;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); all(c, test, out); } } return out; };
const line = { id: 'B1', bill_id: 'B1', bill_no: 'N-7', supplier_id: 'sup', supplier_name: 'Supplier', date: '2026-12-20', created_at: '2026-12-20T10:00:00Z', payment_type: 'CREDIT', total_amount: 500, paid_amount: 0, quantity: 1 };
const KEYS = { p: 'onPay', e: 'onEdit', r: 'onReturn', d: 'onDuplicate', Delete: 'onDeleteBill' };
let dom; let root;
beforeEach(() => { dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; });
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });

/** The real list with one bill; each key is pressed on its row, then its own Record payment. */
const pressed = async (paying) => {
  const { createRoot } = await import('react-dom/client');
  const { decorateBills } = await import('../lib/register');
  const { default: BillRegister } = await import('./BillRegister');
  const bills = decorateBills([{ ...line, lines: [line], total: 500, paid: 0, due: 500 }], { today: '2026-12-26', suppliers: [] });
  const on = Object.fromEntries(Object.values(KEYS).map((k) => [k, vi.fn()]));
  root = createRoot(dom.container);
  await act(async () => root.render(<BillRegister bills={bills} today="2026-12-26" {...on} paying={paying} />));
  const list = all(document.body, (p) => typeof p.onKeyDown === 'function' && p.role !== 'tablist').at(-1);
  const row = { dataset: { id: bills[0].id }, closest: () => row };
  const key = (k) => act(async () => props(list).onKeyDown({ target: row, key: k, preventDefault() {} }));
  for (const k of Object.keys(KEYS)) await key(k);
  await key('Enter');
  const own = all(document.body, (_p, el) => el.nodeName === 'BUTTON' && /^Record payment$/.test(el.textContent));
  expect(own.length).toBeGreaterThan(0);
  for (const b of own) await act(async () => props(b).onClick({ stopPropagation() {}, preventDefault() {} }));
  return Object.fromEntries(Object.entries(on).map(([k, f]) => [k, f.mock.calls.length > 0]));
};

describe('the keys and buttons of a bill in the list', () => {
  it('act as drawn', async () => { expect(Object.values(await pressed(false))).toEqual([true, true, true, true, true]); });
  it('do nothing while a pay dialog is open', async () => { expect(Object.values(await pressed(true))).toEqual([false, false, false, false, false]); });
});
