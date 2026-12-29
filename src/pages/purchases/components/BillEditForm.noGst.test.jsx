import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../../test/miniDom';
import { computePurchaseLineTax } from '../../../lib/purchaseLineTax';

/**
 * Edit bill in a shop without GST, a bill saved while the shop had it. The form has no GST
 * fields then: every line goes out with its saved total, and nothing about its GST or
 * round-off is sent, so the server keeps what the line has.
 */
globalThis.React = React;
const { default: BillEditForm } = await import('./BillEditForm.jsx');

const SHOP = { id: 'shop', gst_no: '32CCCCC2222C1Z7', state: 'Kerala', tax_mode: 'EXCLUSIVE' };
const HOME = '32AAAAA0000A1Z5';
const r2 = (n) => Math.round(n * 100) / 100;
/** A line as New bill saved it. */
const saved = (id, amount, rate, withGst, roundOff = 0) => {
  const t = computePurchaseLineTax({ amount, rate, business: SHOP, supplierGstin: HOME, inclusive: withGst });
  return {
    id, linked_product_id: 'p1', quantity: 2, notes: '', prices_include_gst: withGst, total_amount: r2(t.billTotal + roundOff), round_off: roundOff || null,
    tax_rate: rate, taxable_amount: t.taxable, cgst_amount: t.cgst, sgst_amount: t.sgst, igst_amount: t.igst,
  };
};

let dom; let root;
const propsOf = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps'))] || {};
const find = (n, test) => (test(propsOf(n)) ? n : [...(n.childNodes || [])].reduce((hit, c) => hit || find(c, test), null));
/** Opens the bill, changes it if asked to, presses Save, gives what the page is handed. */
const save = async (business, lines, { type = 'CREDIT', change, late } = {}) => {
  const onSave = vi.fn(async () => ({}));
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  const bill = { id: 'B1', bill_id: 'B1', date: '2026-12-20', supplier_id: 's1', payment_type: type, bill_no: 'X1', lines };
  const show = (props) => act(async () => { root.render(
    <BillEditForm bill={bill} suppliers={[{ id: 's1', name: 'Supplier', gstin: HOME }]} products={[{ id: 'p1', name: 'Item' }]}
      business={business} onSave={onSave} onCancel={() => {}} taxEnabled billGst {...props} />); });
  if (late) await show(late); // what the page has when the form opens
  await show();
  if (change) await act(async () => { propsOf(find(dom.container, (p) => p['data-line-total'] === lines[0].id)).onChange({ target: { value: change } }); });
  await act(async () => { propsOf(find(dom.container, (p) => p.onSubmit)).onSubmit({ preventDefault() {} }); });
  expect(onSave).toHaveBeenCalledTimes(1);
  return onSave.mock.calls[0][0].lines;
};
beforeEach(() => { dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; });
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); });

describe.each([
  ['Composition', { ...SHOP, gst_registration_type: 'COMPOSITION' }],
  ['not registered', { ...SHOP, gst_registration_type: 'UNREGISTERED' }],
])('a shop that is %s now', (_shop, business) => {
  it.each([
    ['before GST', [saved('a', 100, 18, false)]],
    ['before GST, with a round-off', [saved('a', 100, 18, false), saved('b', 200, 18, false, 0.4)]],
    ['with GST, with a round-off', [saved('a', 118, 18, true), saved('b', 236, 18, true, 0.4)]],
    ['before GST, paid in cash', [saved('a', 100, 18, false)], 'CASH'],
    ['with GST', [saved('a', 118, 18, true)]],
    ['both ways', [saved('a', 100, 18, false), saved('b', 236, 18, true, -0.3)]],
  ])('%s: saved with nothing changed, each line goes out as it is', async (_n, lines, type) => {
    const sent = await save(business, lines, { type });
    expect(sent.map((l) => [l.id, l.quantity, l.total_amount])).toEqual(lines.map((l) => [l.id, l.quantity, l.total_amount]));
    for (const l of sent) expect([l.taxParams, 'round_off' in l, 'prices_include_gst' in l]).toEqual([undefined, false, false]);
  });

  it('an amount that is changed goes out as typed, without GST', async () => {
    const [l] = await save(business, [saved('a', 100, 18, false)], { change: '150' });
    expect([l.total_amount, l.taxParams, 'round_off' in l, 'prices_include_gst' in l]).toEqual([150, undefined, false, false]);
  });
});

it('a regular shop still sends the choice, the GST and the round-off', async () => {
  const [a, b] = await save(SHOP, [saved('a', 100, 18, false), saved('b', 200, 18, false, 0.4)]);
  expect([a.total_amount, a.taxParams.p_taxable_amount, a.round_off, a.prices_include_gst]).toEqual([118, 100, 0, false]);
  expect([b.total_amount, b.taxParams.p_taxable_amount, b.round_off, b.prices_include_gst]).toEqual([236.4, 200, 0.4, false]);
});

describe('a regular shop, the form opened before the page has read everything', () => {
  it.each([
    ['no profile yet', { business: null }],
    ['a stand-in profile', { business: { currencySymbol: '$' } }],
    ['the tax columns not answered', { taxEnabled: false }],
  ])('%s: the bill goes out as always', async (_n, late) => {
    const [l] = await save(SHOP, [saved('a', 100, 18, false)], { late });
    expect([l.total_amount, l.taxParams.p_taxable_amount, l.prices_include_gst]).toEqual([118, 100, false]);
  });
});

it('opened without GST, the shop turns regular meanwhile: the bill still goes out as it is', async () => {
  const [l] = await save(SHOP, [saved('a', 100, 18, false)], { late: { business: { ...SHOP, gst_registration_type: 'UNREGISTERED' } } });
  expect([l.total_amount, l.taxParams, 'round_off' in l, 'prices_include_gst' in l]).toEqual([118, undefined, false, false]);
});
