import React from 'react';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';

/**
 * What the web return form sends for each line: the bill line's own price,
 * unrounded. The server records quantity x rate from it, so a price cut to
 * the paisa pays the wrong amount (3 for Rs 100 paid 99.99).
 */
vi.mock('../../../lib/supabase', () => ({ supabase: {} }));

globalThis.React = React;

let dom;
afterEach(() => dom?.cleanup());

const walk = (node, out = []) => {
  out.push(node);
  for (const c of node.childNodes || []) walk(c, out);
  return out;
};
// The miniDom fires no events; React keeps each element's handlers on it.
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];

/** Fills in the quantities, saves, and returns what was handed to the save. */
async function sendReturn(sale, quantities, taxMode = 'EXCLUSIVE') {
  dom = installMiniDom();
  const { act } = await import('react');
  const { createRoot } = await import('react-dom/client');
  const { default: SalesReturnForm } = await import('./SalesReturnForm.jsx');
  const onSave = vi.fn();
  const root = createRoot(dom.container);
  await act(async () => {
    root.render(<SalesReturnForm sale={sale} clients={[]} onSave={onSave} taxMode={taxMode} />);
  });
  const byTag = (tag) => walk(dom.container).filter((n) => n.nodeName === tag);
  for (const [name, qty] of Object.entries(quantities)) {
    const input = byTag('INPUT').find((n) => n.getAttribute('aria-label') === `Quantity of ${name} to return`);
    await act(async () => { props(input).onChange({ target: { value: String(qty) } }); });
  }
  const screen = dom.container.textContent;
  await act(async () => { props(byTag('FORM')[0]).onSubmit({ preventDefault() {} }); });
  await act(async () => root.unmount());
  expect(onSave).toHaveBeenCalledTimes(1);
  return { sent: onSave.mock.calls[0][0], screen };
}

const line = (quantity, rate, taxRate = 0, name = 'Item') => ({ id: name, name, quantity, rate, taxRate });
const billOf = (items, extra = {}) => ({ id: 'SAL-1', totalAmount: 100, paymentMethod: 'CASH', items, ...extra });
/** quantity x rate as the server records it (line_total), to the paisa. */
const recorded = (sent) => Math.round(sent.items.reduce((a, l) => a + l.quantity * l.rate, 0) * 100) / 100;

// [name, units sold, price of one, units back, refund]
const UNITS = [
  ['3 packets for Rs 100, all back', 3, 100 / 3, 3, 100],
  ['12 packets for Rs 100, all back', 12, 100 / 12, 12, 100],
  ['24 packets for Rs 100, all back', 24, 100 / 24, 24, 100],
  ['1 kg kept in grams at Rs 45, all back', 1000, 0.045, 1000, 45],
  ['weighed 750 g at Rs 86.50 a kg', 750, 0.0865, 750, 64.88],
  ['weighed 4.393 kg at Rs 391.44', 4.393, 391.44, 4.393, 1719.6],
  ['1 of 3 packets', 3, 100 / 3, 1, 33.33],
  ['2 of 3 packets', 3, 100 / 3, 2, 66.67],
  ['250 g of the kilo', 1000, 0.045, 250, 11.25],
];

describe('return form: the bill line\'s price goes unrounded', () => {
  for (const taxMode of ['EXCLUSIVE', 'INCLUSIVE']) {
    for (const gst of [0, 12]) {
      for (const [name, sold, rate, back, refund] of UNITS) {
        it(`${name} (${taxMode}, GST ${gst}%)`, async () => {
          const { sent } = await sendReturn(billOf([line(sold, rate, gst)]), { Item: back }, taxMode);
          expect(sent.items).toEqual([{ id: 'Item', name: 'Item', quantity: back, rate, taxRate: gst }]);
          expect(sent.total_amount).toBe(refund);
          expect(recorded(sent)).toBe(refund);
        });
      }
    }
  }

  // A bill made by the GST-after-discount rule: the server works the refund
  // out from the recorded lines, plus GST when prices were before GST.
  for (const [taxMode, gst, discount, refund] of [
    ['EXCLUSIVE', 0, 0, 100], ['EXCLUSIVE', 12, 0, 112], ['EXCLUSIVE', 12, 10, 100.8],
    ['INCLUSIVE', 0, 0, 100], ['INCLUSIVE', 12, 0, 100], ['INCLUSIVE', 12, 10, 90],
  ]) {
    it(`discounted-GST bill, 12 for Rs 100 (${taxMode}, GST ${gst}%, discount ${discount})`, async () => {
      const sale = billOf([line(12, 100 / 12, gst)], { gst_after_discount: true, discount });
      const { sent } = await sendReturn(sale, { Item: 12 }, taxMode);
      expect(sent.items[0].rate).toBe(100 / 12);
      expect(sent.total_amount).toBe(refund);
    });
  }

  it('a whole bill of several such lines refunds the sum of its lines', async () => {
    const sale = billOf([line(3, 100 / 3, 0, 'A'), line(24, 100 / 24, 0, 'B'), line(1000, 0.045, 0, 'C')]);
    const { sent } = await sendReturn(sale, { A: 3, B: 24, C: 1000 });
    expect(sent.total_amount).toBe(245);
    expect(recorded(sent)).toBe(245);
  });

  it('a bill with no stored price: the shared-out price is not rounded either', async () => {
    const sale = billOf([{ id: 'Item', name: 'Item', quantity: 3 }]);
    const { sent } = await sendReturn(sale, { Item: 3 });
    expect(sent.total_amount).toBe(100);
  });

  it('the screen still shows the price to the paisa', async () => {
    const { screen } = await sendReturn(billOf([line(3, 100 / 3)]), { Item: 3 });
    expect(screen).toContain('Sold 3 at ₹33.33');
  });
});
