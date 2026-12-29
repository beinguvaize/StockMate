import React, { act } from 'react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../../test/miniDom';
import { computePurchaseLineTax } from '../../../lib/purchaseLineTax';

/**
 * Edit bill opened and saved with nothing changed: every line goes out as it was saved,
 * also when the bill holds lines typed with GST and lines typed before GST.
 */
globalThis.React = React;
const { default: BillEditForm, editStartState } = await import('./BillEditForm.jsx');

const SHOP = { gst_no: '32CCCCC2222C1Z7', state: 'Kerala', tax_mode: 'EXCLUSIVE' };
const HOME = '32AAAAA0000A1Z5';
const AWAY = '29AAAAA0000A1Z1';
const r2 = (n) => Math.round(n * 100) / 100;

/** A line as New bill saves it. withGst null: saved by an app that did not send the choice. */
const saved = (id, amount, rate, withGst, { roundOff = 0, gstin = HOME } = {}) => {
  const t = computePurchaseLineTax({ amount, rate, business: SHOP, supplierGstin: gstin, inclusive: withGst !== false });
  return {
    id, linked_product_id: 'p1', quantity: 2, notes: '', prices_include_gst: withGst,
    total_amount: r2(t.billTotal + roundOff), round_off: roundOff || null, tax_rate: t.recorded ? rate : null,
    ...(t.recorded ? { taxable_amount: t.taxable, cgst_amount: t.cgst, sgst_amount: t.sgst, igst_amount: t.igst } : {}),
  };
};
const money = (l) => ({
  id: l.id, total: l.total_amount, roundOff: l.round_off || 0,
  taxable: l.taxable_amount ?? null, cgst: l.cgst_amount ?? null, sgst: l.sgst_amount ?? null, igst: l.igst_amount ?? null,
});
const sentMoney = (l) => money({
  ...l, ...(l.taxParams?.p_tax_rate != null ? {
    taxable_amount: l.taxParams.p_taxable_amount, cgst_amount: l.taxParams.p_cgst_amount,
    sgst_amount: l.taxParams.p_sgst_amount, igst_amount: l.taxParams.p_igst_amount,
  } : {}),
});

let dom; let root;
const propsOf = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps'))] || {};
const find = (n, test) => (test(propsOf(n)) ? n : [...(n.childNodes || [])].reduce((hit, c) => hit || find(c, test), null));
/** Opens the bill, presses Save, gives what the page is handed. */
const saveUnchanged = async (lines, gstin = HOME) => {
  const onSave = vi.fn(async () => ({}));
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  const bill = { id: 'B1', bill_id: 'B1', date: '2026-12-20', supplier_id: 's1', payment_type: 'CREDIT', bill_no: 'X1', lines };
  await act(async () => { root.render(
    <BillEditForm bill={bill} suppliers={[{ id: 's1', name: 'Supplier', gstin }]} products={[{ id: 'p1', name: 'Item' }]}
      business={SHOP} onSave={onSave} onCancel={() => {}} taxEnabled billGst />); });
  await act(async () => { propsOf(find(dom.container, (p) => p.onSubmit)).onSubmit({ preventDefault() {} }); });
  expect(onSave).toHaveBeenCalledTimes(1);
  return onSave.mock.calls[0][0].lines;
};
beforeEach(() => { dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; });
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); });

const WITH = saved('W', 118, 18, true);
const BEFORE = saved('B', 118, 18, false);
const NO_RATE = saved('N', 50, null, true);
const NO_RATE_BEFORE = saved('M', 50, null, false);

describe('a bill of both ways, saved with nothing changed', () => {
  it.each([
    ['with GST first', [WITH, BEFORE]],
    ['before GST first', [BEFORE, WITH]],
    ['a line with no rate first', [NO_RATE, BEFORE, WITH]],
    ['a line with no rate last', [BEFORE, WITH, NO_RATE]],
    ['the only with-GST line has no rate', [BEFORE, NO_RATE]],
    ['the only before-GST line has no rate', [NO_RATE_BEFORE, WITH]],
    ['with a round-off, with GST first', [WITH, saved('B', 118, 18, false, { roundOff: 0.4 })]],
    ['with a round-off, before GST first', [BEFORE, saved('W', 118.3, 18, true, { roundOff: -0.3 })]],
    ['one paisa and other small amounts', [saved('B', 0.01, 18, false), saved('W', 0.03, 18, true), saved('C', 0.02, 28, true)]],
    ['odd paise', [saved('W', 99.99, 5, true), saved('B', 33.33, 12, false), saved('C', 1234.57, 28, true)]],
    ['a line saved without the choice, its total with GST', [BEFORE, saved('O', 236, 18, null)]],
  ])('%s: each line and what is owed stay', async (_n, lines) => {
    const sent = await saveUnchanged(lines);
    expect(sent.map(sentMoney)).toEqual(lines.map(money));
  });

  it('a supplier of another state: the IGST stays', async () => {
    const lines = [saved('B', 33.33, 18, false, { gstin: AWAY }), saved('W', 99.99, 18, true, { gstin: AWAY })];
    expect((await saveUnchanged(lines, AWAY)).map(sentMoney)).toEqual(lines.map(money));
  });

  it('is shown With GST, each line as its total', () => {
    for (const lines of [[WITH, BEFORE], [BEFORE, WITH]]) {
      const s = editStartState(lines, SHOP);
      expect(s.basis).toBe(true);
      expect(lines.map(s.shown).sort()).toEqual(['118', '139.24']);
    }
  });

  it('round-offs on two lines still go out as one on the last line; what is owed stays', async () => {
    const lines = [saved('W', 118, 18, true, { roundOff: 0.4 }), saved('B', 100, 18, false, { roundOff: 0.3 })];
    const sent = await saveUnchanged(lines);
    expect(sent.map((l) => l.round_off)).toEqual([0, 0.7]);
    expect(sent.map((l) => l.taxParams.p_taxable_amount)).toEqual(lines.map((l) => l.taxable_amount));
    expect(r2(sent.reduce((s, l) => s + l.total_amount, 0))).toBe(r2(lines.reduce((s, l) => s + l.total_amount, 0)));
  });
});

it('a before-GST line shown with GST never moves a paisa, whatever the amount and rate', () => {
  const wrong = [];
  for (const gstin of [HOME, AWAY]) for (const rate of [0, 0.25, 1.5, 3, 5, 6, 12, 18, 28, 40]) {
    for (let p = 0; p <= 3000; p += 1) {
      const l = saved('B', p / 100, rate, false, { gstin });
      const again = computePurchaseLineTax({ amount: Number(editStartState([l, WITH], SHOP).shown(l)), rate, business: SHOP, supplierGstin: gstin, inclusive: true });
      if (again.billTotal !== l.total_amount || again.taxable !== l.taxable_amount || again.cgst !== l.cgst_amount
        || again.sgst !== l.sgst_amount || again.igst !== l.igst_amount) wrong.push([rate, p]);
    }
  }
  expect(wrong).toEqual([]);
});

describe('a bill of one way opens as it always did', () => {
  it.each([
    ['with GST', [WITH, NO_RATE], true, ['118', '50']],
    ['before GST', [BEFORE, NO_RATE_BEFORE], false, ['118', '50']],
    ['before GST with a round-off', [BEFORE, saved('C', 100, 5, false, { roundOff: 0.4 })], false, ['118', '100']],
    ['before GST and an old line with no GST', [BEFORE, saved('O', 50, null, null)], false, ['118', '50']],
    ['no choice saved, no GST', [saved('O', 50, null, null)], true, ['50']],
    ['no choice saved, GST by the old rule', [saved('O', 236, 18, null)], false, ['236']],
  ])('%s', (_n, lines, basis, shown) => {
    const s = editStartState(lines, SHOP);
    expect([s.basis, lines.map(s.shown)]).toEqual([basis, shown]);
  });
});
