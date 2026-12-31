import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../../test/miniDom';

globalThis.React = React;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))] || {};
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c))) out.push(c); all(c, test, out); } } return out; };
const line = { id: 'B1', bill_id: 'B1', bill_no: 'N-7', supplier_id: 'sup', supplier_name: 'Supplier', date: '2026-12-20', created_at: '2026-12-20T10:00:00Z', payment_type: 'CREDIT', total_amount: 500, paid_amount: 0, quantity: 1 };
let dom; let root;
beforeEach(() => { dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; });
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });

const press = async (key, paying) => {
  const { createRoot } = await import('react-dom/client');
  const { decorateBills } = await import('../lib/register');
  const { default: BillRegister } = await import('./BillRegister');
  const bills = decorateBills([{ ...line, lines: [line], total: 500, paid: 0, due: 500 }], { today: '2026-12-26', suppliers: [] });
  const onPay = vi.fn(); const onEdit = vi.fn();
  root = createRoot(dom.container);
  await act(async () => root.render(<BillRegister bills={bills} today="2026-12-26" onPay={onPay} onEdit={onEdit} paying={paying} />));
  const list = all(document.body, (p) => typeof p.onKeyDown === 'function' && p.role !== 'tablist').at(-1);
  const row = { dataset: { id: bills[0].id }, closest: () => row };
  await act(async () => props(list).onKeyDown({ target: row, key, preventDefault() {} }));
  return { onPay, onEdit };
};

describe('the P key on a bill of the list', () => {
  it('opens the payment', async () => { expect((await press('p', false)).onPay).toHaveBeenCalledTimes(1); });
  it('does nothing while a pay dialog is open', async () => { expect((await press('p', true)).onPay).not.toHaveBeenCalled(); });
});
