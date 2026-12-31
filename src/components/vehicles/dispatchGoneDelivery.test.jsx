import React, { act } from 'react';
import { it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';
import DispatchScreen from './DispatchScreen';

const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const find = (el, tag) => el.childNodes.flatMap((c) => [...(c.nodeName?.toLowerCase() === tag ? [c] : []), ...(c.childNodes ? find(c, tag) : [])]);
const A = { id: 'i1', invoice_number: 'N1', client_name: 'Client A', grand_total: 100 };
const B = { id: 'i2', invoice_number: 'N2', client_name: 'Client B', grand_total: 250 };
const C = { id: 'i3', invoice_number: 'N3', client_name: 'Client C', grand_total: 40 };
let dom, root;
beforeEach(() => { dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; });
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); });

// The form opens on A and B; `then` is the list after it was read again.
async function open(then) {
  const onDispatch = vi.fn(async () => ({ success: true, error: null }));
  const el = dom.container;
  root = (await import('react-dom/client')).createRoot(el);
  const show = (pending) => act(async () => root.render(
    <DispatchScreen vehicles={[{ id: 'v1', name: 'Van 1' }]} employees={[{ id: 'd1', name: 'Driver A' }]} pending={pending} deliveryInvoices={[A, B, C]}
      vanStockFor={() => []} today="2026-11-28" sym="₹" onDispatch={onDispatch} onClose={() => {}} onDone={() => {}} />));
  await show([A, B]);
  await act(async () => props(find(el, 'select')[1]).onChange({ target: { value: 'd1' } }));
  await show(then);
  const send = () => act(async () => props(find(el, 'form')[0]).onSubmit({ preventDefault() {} }));
  return { el, onDispatch, send };
}

it('a delivery cancelled while the form is open is neither counted nor sent', async () => {
  const { el, onDispatch, send } = await open([A]);
  expect(el.textContent).toContain('1 of 1 delivery');
  expect(el.textContent).toContain('Deselect all');
  expect(el.textContent).toContain('Total ₹100.00');
  await send();
  expect(onDispatch).toHaveBeenCalledWith(expect.objectContaining({ assignedOrders: ['i1'], targetAmount: 100 }));
});

it('all of them cancelled: nothing is sent', async () => {
  const { el, onDispatch, send } = await open([]);
  await send();
  expect(onDispatch).not.toHaveBeenCalled();
  expect(el.textContent).toContain('Select at least 1 delivery');
});

it('a delivery new in the list comes unticked, as before', async () => {
  const { el, onDispatch, send } = await open([A, B, C]);
  expect(el.textContent).toContain('2 of 3 deliveries');
  await send();
  expect(onDispatch.mock.calls[0][0].assignedOrders).toEqual(['i1', 'i2']);
});
