import React from 'react';
import { it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';

/**
 * A bill of 500 with its GST inside, in a shop that now adds GST on top: by the shop's
 * setting its return is 590, and the server books 500. While the bill is not checked, the
 * real form says so and its button names no amount.
 */
globalThis.React = React;
let dom; let root; let act; let saved; let Form;
const sale = { id: 'S1', totalAmount: 500, gst_after_discount: true, items: [{ id: 'A', name: 'Rice', quantity: 1, rate: 500, taxRate: 18 }] };
const show = (known, extra = {}) => act(async () => root.render(<Form sale={sale} clients={[]} taxMode="EXCLUSIVE" known={known} onSave={(p) => saved.push(p)} {...extra} />));
beforeEach(async () => {
  dom = installMiniDom(); ({ act } = React); globalThis.IS_REACT_ACT_ENVIRONMENT = true; saved = [];
  const { createRoot } = await import('react-dom/client');
  ({ default: Form } = await import('./SalesReturnForm'));
  root = createRoot(dom.document.createElement('div'));
});
afterEach(async () => { await act(async () => root.unmount()); dom.restore?.(); });

const all = () => { const out = []; const walk = (n) => { out.push(n); (n.childNodes || []).forEach(walk); }; walk(root._internalRoot.containerInfo); return out; };
const props = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps'))] || {};
const by = (f) => all().find((n) => f(props(n)));
const note = () => by((p) => p['data-testid'] === 'figure-unsure')?.textContent;
const button = () => by((p) => p.type === 'submit');
const pick = () => act(async () => props(by((p) => p['aria-label'] === 'Quantity of Rice to return')).onChange({ target: { value: '1' } }));

it.each([['asking', 'Checking how this bill was made'], ['failed', 'This bill could not be checked']])('%s: said beside the figure, no amount on the button, and it can be saved', async (unsure, words) => {
  await show({ way: null, paid: null, back: new Map(), returned: 0, unsure });
  expect(note()).toBeUndefined();
  await pick();
  expect(note()).toContain(words);
  expect(by((p) => p['data-testid'] === 'walkin-amount').textContent).toBe('About ₹590');
  expect(button().textContent).toBe('Process return and pay');
  expect(props(button()).disabled).toBe(false);
  await act(async () => props(all().find((n) => n.nodeName === 'FORM')).onSubmit({ preventDefault() {} }));
  expect(saved).toHaveLength(1);
});
it('the answer is there: the bill\'s own figure, said as certain', async () => {
  await show({ way: null, paid: null, unsure: 'asking' }); await pick();
  await show({ way: 'INCLUSIVE', paid: 500, back: new Map(), returned: 0 });
  expect(note()).toBeUndefined();
  expect(button().textContent).toBe('Process return and pay ₹500');
});
it('a server without the function: as today', async () => {
  await show(null); await pick();
  expect(note()).toBeUndefined();
  expect(button().textContent).toBe('Process return and pay ₹590');
});
it('kept as credit: the button names no amount either', async () => {
  await show({ way: null, paid: null, unsure: 'failed' }, { clients: [{ id: 'C1', name: 'Asha' }], sale: { ...sale, shopId: 'C1' } });
  await pick();
  expect(button().textContent).toBe('Process return');
});
