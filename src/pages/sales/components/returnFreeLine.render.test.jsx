import React from 'react';
import { it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';

/** The real return form on a bill with free pieces, for a walk-in. */
globalThis.React = React;
let dom; let root; let act; let saved;
beforeEach(async () => {
  dom = installMiniDom(); ({ act } = React); globalThis.IS_REACT_ACT_ENVIRONMENT = true; saved = [];
  const { createRoot } = await import('react-dom/client');
  const { default: SalesReturnForm } = await import('./SalesReturnForm');
  root = createRoot(dom.document.createElement('div'));
  const sale = { id: 'S1', totalAmount: 900, discount: 100, items: [{ id: 'A', name: 'Rice', quantity: 10, rate: 100 }, { id: 'B', name: 'Cup', quantity: 5, rate: 0 }] };
  vi.stubGlobal('alert', vi.fn());
  await act(async () => root.render(<SalesReturnForm sale={sale} clients={[]} taxMode="NONE" onSave={(p) => saved.push(p)} />));
});
afterEach(async () => { await act(async () => root.unmount()); vi.unstubAllGlobals(); dom.restore?.(); });

const all = () => { const out = []; const walk = (n) => { out.push(n); (n.childNodes || []).forEach(walk); }; walk(root._internalRoot.containerInfo); return out; };
const props = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps'))] || {};
const by = (f) => all().find((n) => f(props(n)));
const type = (name, v) => act(async () => props(by((p) => p['aria-label'] === `Quantity of ${name} to return`)).onChange({ target: { value: v } }));
const submit = () => act(async () => props(all().find((n) => n.nodeName === 'FORM')).onSubmit({ preventDefault() {} }));
const button = () => props(by((p) => p.type === 'submit'));

it('all of it back: what was paid', async () => {
  expect(button().disabled).toBe(true);
  await type('Rice', '10'); await type('Cup', '5'); await submit();
  expect(saved[0]).toMatchObject({ total_amount: 900, refund_method: 'CASH' });
  expect(saved[0].items.map((i) => i.rate)).toEqual([100, 0]);
});
it('the free pieces alone: nothing goes back, and it can be saved', async () => {
  await type('Cup', '5');
  expect(button().disabled).toBe(false);
  expect(by((p) => p['data-testid'] === 'nothing-back')).toBeTruthy();
  expect(by((p) => p['data-testid'] === 'walkin-amount')).toBeFalsy();
  await submit();
  expect(saved[0]).toMatchObject({ total_amount: 0 });
});
