import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

vi.mock('../../hooks/useAccounts', () => ({
  useAccounts: () => ({ accounts: [{ id: 'A1', type: 'CASH' }], balances: { A1: 300 }, ledgerError: null, ledgerLoading: false }),
}));
vi.mock('../../lib/supabase', () => ({ supabase: {}, restRpc: vi.fn() }));

import { ReverseCollectionView, LowBalanceWarning } from './ReverseCollectionDialog';
import { MoneyOnBillView } from './MoneyOnBill';
import SaveFailedCard from '../../pages/sales/components/pos/SaveFailedCard';
import { ReverseCollectionContext, NO_REVERSE } from './reverseCollectionContext';
import { billMoney } from '../../lib/reverseCollection';
import { MenuItem } from '../ui/RowMenu';

globalThis.React = React;

const walk = (node, out = []) => {
  if (Array.isArray(node)) { node.forEach((n) => walk(n, out)); return out; }
  if (!node || typeof node !== 'object' || !node.props) return out;
  out.push(node);
  ['children', 'header', 'footer'].forEach((k) => walk(node.props[k], out));
  return out;
};
const textOf = (n) => (n == null || typeof n === 'boolean' ? '' : typeof n === 'string' || typeof n === 'number' ? String(n) : Array.isArray(n) ? n.map(textOf).join('') : textOf(n.props?.children));
// The Dialog draws through a portal: call the view, then render what is inside it.
const draw = (props) => {
  const tree = ReverseCollectionView(props);
  return { tree, html: renderToStaticMarkup(<>{tree.props.title}{tree.props.subtitle}{tree.props.children}{tree.props.footer}</>) };
};

const rows = [
  { id: 'c1', ref_id: 'S1', ref_type: 'SALE', note: 'Collection on sale', direction: 'IN', amount: 600, mode: 'CASH', date: '2026-12-15', account_id: 'A1' },
];
const col = billMoney(rows, 'S1').collections[0];
const sale = { ref: 'Bill 2418', clientName: 'Suresh Electricals' };
const base = {
  sale, step: 'form', collection: col, amountText: '600', reason: '',
  after: { paidBefore: 600, paid: 0, dueBefore: 400, due: 1000 }, onAmount() {}, onReason() {},
  onReview() {}, onBack() {}, onCancel() {}, onConfirm() {}, onChoose() {}, onContinue() {}, onReread() {},
};

describe('dialog state A: opened, empty reason', () => {
  const { tree, html } = draw(base);
  it('shows the collection, the amount prefilled with all that is left, and the limit', () => {
    expect(html).toContain('Reverse collection');
    expect(html).toContain('Bill 2418 · Suresh Electricals');
    expect(html).toContain('Collected 15 Dec · Cash');
    expect(html).toContain('value="600"');
    expect(html).toContain('₹600 left to reverse on this collection.');
  });
  it('Review stays disabled until a reason is typed', () => {
    const review = walk(tree).find((e) => textOf(e).trim() === 'Review' && e.props.onClick);
    expect(review.props.disabled).toBe(true);
    expect(html).toContain('Add a reason to continue');
  });
});

describe('dialog state B: filled, part reversal', () => {
  const { tree, html } = draw({ ...base, amountText: '540', reason: 'Typed 600, customer paid 60', after: { paidBefore: 600, paid: 60, dueBefore: 400, due: 940 } });
  it('previews paid and due', () => {
    expect(html).toContain('₹600 → ₹60');
    expect(html).toContain('₹400 → ₹940');
  });
  it('Review ₹540 is enabled and goes to the confirm step, not the write', () => {
    const onReview = vi.fn(); const onConfirm = vi.fn();
    const t = ReverseCollectionView({ ...base, amountText: '540', reason: 'x', onReview, onConfirm });
    const review = walk(t).find((e) => textOf(e).trim() === 'Review ₹540');
    expect(review.props.disabled).toBeFalsy();
    review.props.onClick();
    expect(onReview).toHaveBeenCalled();
    expect(onConfirm).not.toHaveBeenCalled();
    expect(tree).toBeTruthy();
  });
});

describe('dialog state C: more than left', () => {
  const { tree, html } = draw({ ...base, amountText: '700', reason: 'typo' });
  it('says so under the amount and blocks Review', () => {
    expect(html).toContain('Only ₹600 of this collection is left to reverse.');
    expect(html).toContain('aria-invalid="true"');
    expect(walk(tree).find((e) => textOf(e).trim() === 'Review' && e.props.onClick).props.disabled).toBe(true);
  });
});

describe('dialog state D: confirm', () => {
  const props = {
    ...base, step: 'confirm', amountText: '540', reason: 'Typed 600, customer paid 60',
    confirmSentence: '₹540 goes back out of Cash today. Bill will show ₹60 paid, ₹940 due.',
    clientLine: 'Suresh Electricals will owe ₹540 more.',
  };
  const { tree, html } = draw(props);
  it('says what will happen in plain words', () => {
    expect(textOf(tree.props.title)).toBe('Reverse ₹540 of this collection?');
    expect(html).toContain('₹540 goes back out of Cash today. Bill will show ₹60 paid, ₹940 due.');
    expect(html).toContain('Nothing is deleted');
    expect(html).toContain('Suresh Electricals will owe ₹540 more.');
    expect(html).toContain('Reason: &quot;Typed 600, customer paid 60&quot;');
  });
  it('the red button reads Reverse ₹540 and Enter does not fire it; a click does', () => {
    const onConfirm = vi.fn();
    const t = ReverseCollectionView({ ...props, onConfirm });
    const red = walk(t).find((e) => e.props['data-testid'] === 'reverse-confirm');
    expect(textOf(red)).toBe('Reverse ₹540');
    const ev = { key: 'Enter', preventDefault: vi.fn() };
    red.props.onKeyDown(ev);
    expect(ev.preventDefault).toHaveBeenCalled();
    expect(onConfirm).not.toHaveBeenCalled();
    red.props.onClick();
    expect(onConfirm).toHaveBeenCalledTimes(1);
  });
  it('Cancel comes before the red button; Back to edit goes back', () => {
    const labels = walk(tree).filter((e) => e.props.onClick).map((e) => textOf(e).trim());
    expect(labels.indexOf('Cancel')).toBeLessThan(labels.indexOf('Reverse ₹540'));
    expect(labels).toContain('← Back to edit');
  });
  it('Enter in the amount field goes to Review only on the form step, never on confirm', () => {
    const onReview = vi.fn();
    const form = ReverseCollectionView({ ...base, amountText: '540', reason: 'x', onReview });
    const input = walk(form).find((e) => e.type === 'input');
    input.props.onKeyDown({ key: 'Enter', preventDefault() {} });
    expect(onReview).toHaveBeenCalledTimes(1);
    expect(walk(ReverseCollectionView({ ...props })).find((e) => e.type === 'input')).toBeUndefined();
  });
  it('warns, but does not block, when the account would go below zero', () => {
    const w = renderToStaticMarkup(<LowBalanceWarning tenantId="T" row={rows[0]} amount={540} />);
    expect(w).toContain('Cash will go below zero (−₹240)');
    expect(w).toContain('You can still reverse it');
    expect(renderToStaticMarkup(<LowBalanceWarning tenantId="T" row={rows[0]} amount={200} />)).toBe('');
  });
});

describe('failures', () => {
  it('a refusal says "Not reversed" with the plain sentence', () => {
    const { html } = draw({ ...base, amountText: '540', reason: 'x', failure: { kind: 'refused', text: 'Only ₹60 of this collection is left to reverse.' } });
    expect(html).toContain('Not reversed');
    expect(html).toContain('Only ₹60 of this collection is left to reverse.');
  });
  it('an unconfirmed write never says "Not saved" and offers a re-read', () => {
    const { html } = draw({ ...base, step: 'confirm', amountText: '540', reason: 'x', confirmSentence: 's', failure: { kind: 'unconfirmed' } });
    expect(html).toContain('We could not confirm this reversal.');
    expect(html).toContain('Check the bill before trying again.');
    expect(html).toContain('Re-read the bill');
    expect(html.toLowerCase()).not.toContain('not saved');
  });
});

describe('dialog state E: several collections, pick one', () => {
  const two = billMoney([
    { id: 'u1', ref_id: 'S2', ref_type: 'SALE', note: 'Collection on sale', direction: 'IN', amount: 500, mode: 'UPI', date: '2026-12-10' },
    { id: 'c9', ref_id: 'S2', ref_type: 'SALE', note: 'Collection on sale', direction: 'IN', amount: 1500, mode: 'CASH', date: '2026-12-14' },
    { id: 'r9', ref_id: 'S2', ref_type: 'SALE', note: 'Collection reversed', direction: 'OUT', amount: 200, mode: 'CASH', date: '2026-12-16', reverses_id: 'c9' },
  ], 'S2');
  it('lists each with what is left and the receipt note; Continue needs a choice', () => {
    const { tree, html } = draw({ ...base, step: 'pick', choices: two.open, chosenId: null, till: { amount: 500, when: '8 Dec · Cash' } });
    expect(html).toContain('This bill has more than one collection. Choose which one to reverse.');
    expect(html).toContain('₹500 left');
    expect(html).toContain('₹1,300 left');
    expect(html).toContain('₹200 already reversed');
    expect(html).toContain('not reversible here');
    expect(html).toContain('Client receipts are changed on the receipt, not here.');
    expect(walk(tree).find((e) => textOf(e).trim() === 'Continue').props.disabled).toBe(true);
  });
});

describe('Money on this bill: who sees the action', () => {
  const money = billMoney([
    { id: 't', ref_id: 'S1', ref_type: 'SALE', note: null, direction: 'IN', amount: 0, mode: 'CASH', date: '2026-12-09' },
    ...rows,
    { id: 'r1', ref_id: 'S1', ref_type: 'SALE', note: 'Collection reversed', direction: 'OUT', amount: 540, mode: 'CASH', date: '2026-12-17', reverses_id: 'c1' },
  ], 'S1');
  it('an allowed login sees "left to reverse" and the row menu', () => {
    const h = renderToStaticMarkup(<MoneyOnBillView money={money} canReverse onReverse={() => {}} />);
    expect(h).toContain('₹60 left to reverse');
    expect(h).toContain('aria-haspopup="menu"');
  });
  it('anyone else sees the list with no menu and no "left to reverse"', () => {
    const h = renderToStaticMarkup(<MoneyOnBillView money={money} canReverse={false} />);
    expect(h).toContain('Collected later');
    expect(h).not.toContain('left to reverse');
    expect(h).not.toContain('aria-haspopup');
  });
  it('shows the reversal linked under its collection, and the net', () => {
    const h = renderToStaticMarkup(<MoneyOnBillView money={money} canReverse />);
    expect(h.indexOf('Collected later')).toBeLessThan(h.indexOf('Collection reversed'));
    expect(h).toContain('−₹540');
    expect(h).toContain('Net collected later');
  });
  it('a fully reversed collection has no menu even for the owner', () => {
    const done = billMoney([{ ...rows[0] }, { id: 'r', ref_id: 'S1', ref_type: 'SALE', note: 'Collection reversed', direction: 'OUT', amount: 600, mode: 'CASH', date: '2026-12-17', reverses_id: 'c1' }], 'S1');
    expect(renderToStaticMarkup(<MoneyOnBillView money={done} canReverse />)).not.toContain('aria-haspopup');
  });
});

describe('edit refusal card: Money already collected', () => {
  const failure = {
    code: 'DB-06', title: 'x', headline: 'Not saved · Money already collected', refusal: 'Money already collected', mayHaveSaved: false, advice: '',
    sentence: 'server sentence',
    raw: { message: 'PAID_BELOW_COLLECTED: ₹600.00 was collected on this bill later, more than the new total ₹500.00. Reverse ₹100.00 of that collection first (Reverse collection on this bill), then edit.' },
  };
  const card = (ctx) => renderToStaticMarkup(
    <ReverseCollectionContext.Provider value={{ ...NO_REVERSE, editSaleId: 'S1', ...ctx }}>
      <SaveFailedCard failure={failure} reference="R1" onCheckHistory={() => {}} onRetry={() => {}} onBack={() => {}} />
    </ReverseCollectionContext.Provider>);
  it('an allowed login gets "Reverse ₹100 now"', () => {
    const h = card({ canReverse: true });
    expect(h).toContain('Reverse ₹100 now');
    expect(h).toContain('₹600 was collected on this bill later, more than the new total ₹500.');
  });
  it('anyone else is told to ask the owner and gets no button', () => {
    const h = card({ canReverse: false });
    expect(h).not.toContain('pos-reverse-now');
    expect(h).toContain('Ask the owner to reverse ₹100 of that collection, then edit.');
  });
  it('no provider at all: the old card, untouched', () => {
    const h = renderToStaticMarkup(<SaveFailedCard failure={failure} reference="R1" onCheckHistory={() => {}} onRetry={() => {}} onBack={() => {}} />);
    expect(h).not.toContain('pos-reverse-now');
    expect(h).toContain('Not saved · Money already collected');
  });
  it('after the reversal it says so and the button is gone', () => {
    const h = card({ canReverse: true, lastReversed: { saleId: 'S1', amount: 100 } });
    expect(h).toContain('₹100 was reversed. Press Try again to save your edit.');
    expect(h).not.toContain('pos-reverse-now');
  });
});

describe('round 2 fixes (view)', () => {
  it('the menu sub-line sits under the label, not in the right-hand hint', () => {
    const h = renderToStaticMarkup(<MenuItem sub="Money goes back out of Cash">Reverse collection</MenuItem>);
    expect(h.indexOf('Reverse collection')).toBeLessThan(h.indexOf('Money goes back out of Cash'));
    expect(h).not.toContain('ml-auto');
  });
  it('after an unconfirmed send the red button is hidden and Back is off until Re-read', () => {
    const props = { ...base, step: 'confirm', amountText: '540', reason: 'x', confirmSentence: 's', failure: { kind: 'unconfirmed' }, confirmHidden: true, backDisabled: true };
    const t = ReverseCollectionView(props);
    expect(walk(t).find((e) => e.props['data-testid'] === 'reverse-confirm')).toBeUndefined();
    expect(walk(t).find((e) => textOf(e).trim() === '← Back to edit').props.disabled).toBe(true);
    const shown = walk(ReverseCollectionView({ ...props, confirmHidden: false, backDisabled: false })).find((e) => e.props['data-testid'] === 'reverse-confirm');
    expect(textOf(shown)).toBe('Reverse ₹540');
  });
  const base2 = [
    { id: 'c1', ref_id: 'S1', ref_type: 'SALE', note: 'Collection on sale', direction: 'IN', amount: 98000000.25, mode: 'CASH', date: '2026-12-18', created_at: '2026-12-17T22:13:00Z' },
  ];
  it('collection rows show the cash-book date, not the stamp time', () => {
    const h = renderToStaticMarkup(<MoneyOnBillView money={billMoney(base2, 'S1')} canReverse onReverse={() => {}} />);
    expect(h).toContain('18 Dec · Cash');
    expect(h).not.toMatch(/\d:\d\d/);
  });
  it('"left to reverse" is its own full-width line under the amount, so a long figure cannot squeeze the label', () => {
    const h = renderToStaticMarkup(<MoneyOnBillView money={billMoney(base2, 'S1')} canReverse onReverse={() => {}} />);
    const i = h.indexOf('left-to-reverse');
    expect(h.slice(i - 140, i)).toContain('basis-full');
    expect(h.indexOf('₹9,80,00,000.25')).toBeLessThan(i);
    expect(h).toContain('flex-wrap');
  });
  it('client receipt money is a non-reversible line, so the lines add up to Paid', () => {
    const money = billMoney(base2, 'S1', [{ id: 'RC-7', date: '2026-12-11', payment_method: 'UPI', allocated_to: [{ sale_id: 'S1', amount: 300 }] }]);
    const h = renderToStaticMarkup(<MoneyOnBillView money={money} canReverse onReverse={() => {}} />);
    expect(h).toContain('From client receipt RC-7');
    expect(h).toContain('₹300');
    expect(h).toContain('changed on the receipt, not here');
    expect(h.match(/aria-haspopup/g)).toHaveLength(1);   // only the collection has a menu
  });
});

describe('locked after an unconfirmed send', () => {
  const locked = { ...base, step: 'confirm', amountText: '540', reason: 'x', confirmSentence: 's', failure: { kind: 'unconfirmed' }, backDisabled: true, resend: true };
  it('after Re-read says it has not landed: only "Send again" (same amount) or Close; Back stays off', () => {
    const t = ReverseCollectionView({ ...locked, confirmHidden: false, rereadNote: 'The reversal does not show on the bill yet.' });
    const btns = walk(t).filter((e) => e.props.onClick).map((e) => textOf(e).trim());
    expect(btns).toContain('Send again ₹540');
    expect(btns).toContain('Cancel');
    expect(walk(t).find((e) => textOf(e).trim() === '← Back to edit').props.disabled).toBe(true);
    expect(walk(t).find((e) => e.type === 'input')).toBeUndefined();   // no amount field on this step
  });
  it('a normal first confirm still says Reverse and allows Back', () => {
    const t = ReverseCollectionView({ ...locked, failure: null, backDisabled: false, resend: false });
    expect(textOf(walk(t).find((e) => e.props['data-testid'] === 'reverse-confirm'))).toBe('Reverse ₹540');
    expect(walk(t).find((e) => textOf(e).trim() === '← Back to edit').props.disabled).toBe(false);
  });
});
