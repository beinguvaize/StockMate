import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../../test/miniDom';

/**
 * Lines saved with GST by an app that did not say whether the price held it. Saved again
 * with nothing changed on them they go out as they are: total, no GST, no choice and no
 * cost, so the server moves nothing. Changed, they go out as any line does, with GST.
 */
globalThis.React = React;
vi.mock('../../../lib/rustcore/purchaseShadow', () => ({ shadowPurchase: vi.fn() }));
const { shadowPurchase } = await import('../../../lib/rustcore/purchaseShadow');
const { default: BillEditForm } = await import('./BillEditForm.jsx');

const HOME = '32AAAAA0000A1Z5';
const shop = (mode) => ({ id: 'shop', gst_no: '32CCCCC2222C1Z7', state: 'Kerala', ...(mode ? { tax_mode: mode } : {}) });
const row = (id, total, over = {}) => ({
  id, linked_product_id: 'p1', quantity: 2, notes: 'n', prices_include_gst: null, round_off: null, total_amount: total,
  tax_rate: 18, taxable_amount: 100, cgst_amount: 9, sgst_amount: 9, igst_amount: 0, itc_eligible: true, ...over,
});
const HOLDS = row('h', 118);                                        // the total holds the GST
const APART = row('a', 100);                                        // the GST was saved beside it
const BEFORE = row('b', 118, { prices_include_gst: false });
const WITH = row('w', 118, { prices_include_gst: true });
const bare = (l) => ({ id: l.id, key: l.id, sent: undefined, linked_product_id: 'p1', quantity: 2, total_amount: l.total_amount, unit_cost: null, notes: 'n' });

let dom; let root; let onSave;
const props = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps'))] || {};
const all = (n, test, out = []) => { for (const c of n.childNodes || []) { if (c.nodeType === 1) { if (test(props(c), c)) out.push(c); all(c, test, out); } } return out; };
const find = (test) => all(dom.container, test);
const text = (id) => find((p) => p['data-testid'] === id).map((n) => n.textContent);
const type = (test, value) => act(async () => props(find(test)[0]).onChange({ target: { value } }));
const open = async (lines, mode = 'EXCLUSIVE') => {
  onSave = vi.fn(async () => ({}));
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  const bill = { id: 'B1', bill_id: 'B1', date: '2026-11-20', supplier_id: 's1', payment_type: 'CREDIT', bill_no: 'X1', lines };
  await act(async () => { root.render(
    <BillEditForm bill={bill} suppliers={[{ id: 's1', name: 'One', gstin: HOME }, { id: 's2', name: 'Two', gstin: HOME }]} products={[{ id: 'p1', name: 'Item' }]}
      business={shop(mode)} onSave={onSave} onCancel={() => {}} taxEnabled billGst />); });
};
const save = async () => {
  await act(async () => { props(find((p) => p.onSubmit)[0]).onSubmit({ preventDefault() {} }); });
  expect(onSave).toHaveBeenCalledTimes(1);
  return onSave.mock.calls[0][0].lines;
};
const ORANGE = 'what is owed to the supplier moves with it';
beforeEach(() => { dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; shadowPurchase.mockClear(); });
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); });

describe.each(['EXCLUSIVE', 'INCLUSIVE', undefined])('the shop\'s tax mode is %s', (mode) => {
  it.each([
    ['the total holds the GST', [HOLDS]],
    ['the GST was saved beside the total', [APART]],
    ['both', [HOLDS, APART]],
    ['with a round-off of its own', [row('h', 118.4, { round_off: 0.4 })]],
    ['IGST', [row('h', 118, { cgst_amount: 0, sgst_amount: 0, igst_amount: 18 })]],
  ])('%s: saved with nothing changed, the lines go out as they are', async (_n, lines) => {
    await open(lines, mode);
    expect(dom.container.textContent).not.toContain(ORANGE);
    expect(await save()).toEqual(lines.map(bare));
  });
});

it.each([
  ['before GST', BEFORE, [118, 100, false]],
  ['with GST', WITH, [118, 100, true]],
])('beside a line %s: that one goes out as always, the old ones as they are', async (_n, other, [total, taxable, way]) => {
  for (const lines of [[HOLDS, other], [other, APART], [APART, other, HOLDS]]) {
    await open(lines);
    expect(dom.container.textContent).not.toContain(ORANGE);
    const sent = await save();
    expect(sent.filter((l) => l.id !== other.id)).toEqual(lines.filter((l) => l !== other).map(bare));
    const o = sent.find((l) => l.id === other.id);
    // shown with GST when the bill holds lines of both ways
    expect([o.total_amount, o.taxParams.p_taxable_amount, o.prices_include_gst]).toEqual([total, taxable, lines.includes(HOLDS) ? true : way]);
    await act(async () => root.unmount()); root = null;
  }
});

it('the page shows the saved GST, and says when it is not part of the total', async () => {
  await open([HOLDS]);
  expect(text('line-gst')).toEqual(['incl. ₹18.00 GST']);
  expect(text('line-as-saved')).toEqual([]);
  await act(async () => root.unmount());
  await open([APART]);
  expect(text('line-gst')).toEqual(['GST ₹18.00']);
  expect(text('line-as-saved')).toEqual(['The GST saved on this line is not part of its total. The line stays as it is saved unless you change it.']);
  expect(text('bill-gst')[0]).toMatch(/Taxable value100\.00CGST9\.00SGST9\.00.*Bill total₹100\.00/);
});

describe('a line that is changed goes out with GST, the others stay', () => {
  const amount = (id) => (p) => p['data-line-total'] === id;
  it('its amount', async () => {
    await open([HOLDS, APART]);
    await type(amount('h'), '236');
    const [h, a] = await save();
    expect([h.total_amount, h.taxParams.p_taxable_amount, h.prices_include_gst, h.unit_cost]).toEqual([236, 200, true, 100]);
    expect(a).toEqual(bare(APART));
  });
  it('typed and typed back: as it is', async () => {
    await open([HOLDS]);
    await type(amount('h'), '236'); await type(amount('h'), '118.00');
    expect(await save()).toEqual([bare(HOLDS)]);
  });
  it('its rate', async () => {
    await open([HOLDS]);
    await type((p, el) => el.nodeName === 'SELECT' && /GST/.test(p['aria-label'] || ''), '5');
    const [h] = await save();
    expect([h.total_amount, h.taxParams.p_tax_rate, h.prices_include_gst]).toEqual([118, 5, true]);
  });
  it('the supplier: every line', async () => {
    await open([HOLDS, HOLDS].map((l, i) => ({ ...l, id: `h${i}` })));
    await type((p) => p.id === 'be-supplier', 's2');
    expect((await save()).map((l) => [l.total_amount, l.taxParams.p_taxable_amount])).toEqual([[118, 100], [118, 100]]);
  });
  it('a round-off typed on the bill goes on the last line', async () => {
    await open([HOLDS, { ...HOLDS, id: 'h2' }]);
    await type((p) => p.id === 'pgst-roundoff', '0.4');
    const [h, last] = await save();
    expect(h).toEqual(bare(HOLDS));
    expect([last.total_amount, last.round_off, last.taxParams.p_taxable_amount]).toEqual([118.4, 0.4, 100]);
  });
});

it('a line with no rate and zero GST is a line without GST: it goes out as before', async () => {
  await open([row('z', 100, { tax_rate: null, taxable_amount: null, cgst_amount: 0, sgst_amount: 0, igst_amount: 0 })]);
  expect(text('line-as-saved')).toEqual([]);
  const [z] = await save();
  expect([z.total_amount, z.unit_cost, z.prices_include_gst]).toEqual([100, 50, true]);
});

it('a round-off that sits on an old line is not put on another line as well', async () => {
  await open([row('h', 118.4, { round_off: 0.4 }), WITH]);
  const [h, w] = await save();
  expect(h.total_amount).toBe(118.4);
  expect([w.total_amount, w.round_off]).toEqual([118, 0]);
});

it('the figures the Rust core is compared on are the form\'s own rule, for every line', async () => {
  await open([HOLDS]);
  await save();
  const [, doc, b] = shadowPurchase.mock.calls[0];
  expect([doc.lines.length, b.lines.length, b.lines[0].tax.taxable]).toEqual([1, 1, 100]);
});
