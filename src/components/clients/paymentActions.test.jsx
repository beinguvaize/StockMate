import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import {
  paymentTargetFor, knownBalance, owesAfter, editPatch, editProblem, runPaymentWrite, mayHaveSaved, EDIT_METHODS,
} from './paymentActions';
import { METHODS } from './CollectPaymentDialog';
import PaymentRowMenu, { PaymentMenuItems } from './PaymentRowMenu';
import { EditPaymentView } from './EditPaymentDialog';
import { DeletePaymentView } from './DeletePaymentDialog';

globalThis.React = React;

/**
 * The client ledger's payment actions (mockups clients-19, 20, 21). There is
 * no browser in this suite, so the dialogs are tested through their views:
 * the element tree is walked and a button's own onClick is called, which is
 * the same function a click would run.
 */

// Every element in a tree, looking through children, header and footer props.
const walk = (node, out = []) => {
  if (Array.isArray(node)) { node.forEach(n => walk(n, out)); return out; }
  if (!node || typeof node !== 'object' || !node.props) return out;
  out.push(node);
  ['children', 'header', 'footer'].forEach(k => walk(node.props[k], out));
  return out;
};
const textOf = (node) => {
  if (node === null || node === undefined || typeof node === 'boolean') return '';
  if (typeof node === 'string' || typeof node === 'number') return String(node);
  if (Array.isArray(node)) return node.map(textOf).join('');
  return textOf(node.props?.children);
};
const button = (tree, words) => walk(tree).find(el => el.props.onClick && textOf(el).trim() === words);
// The Dialog draws through a portal, so render what is inside it.
const inside = (tree) => renderToStaticMarkup(<>{tree.props.header}{tree.props.children}{tree.props.footer}</>);

const history = [{ id: 'p1', amount: 3000, date: '2026-11-02', payment_method: 'CASH', notes: 'paid by hand' }];
const payRow = { id: 'p1', type: 'PAYMENT', credit: 3000, date: '2026-11-02' };
const target = { id: 'p1', amount: 3000, date: '2026-11-02', method: 'CASH', methodLabel: 'Cash', notes: 'paid by hand' };

describe('which ledger rows get the payment actions', () => {
  it('gives the ⋮ only to this client\'s own payments, and only with the edit permission', () => {
    expect(paymentTargetFor(payRow, history, true)).toEqual(target);
    expect(paymentTargetFor(payRow, history, false)).toBeNull();
    expect(paymentTargetFor({ ...payRow, id: 'sale-paid-at-till' }, history, true)).toBeNull();
    expect(paymentTargetFor({ id: 'S-1', type: 'SALE', debit: 500 }, history, true)).toBeNull();
    expect(paymentTargetFor({ id: 'p1', type: 'INVOICE' }, history, true)).toBeNull();
  });

  it('draws a ⋮ button named "Payment actions", closed until clicked', () => {
    const out = renderToStaticMarkup(<PaymentRowMenu target={target} onEdit={() => {}} onDelete={() => {}} />);
    expect(out).toContain('aria-label="Payment actions"');
    expect(out).toContain('aria-expanded="false"');
    expect(out).not.toContain('Edit payment');
  });

  it('the menu says Edit payment and a red Delete payment, and each closes the menu first', () => {
    const close = vi.fn(); const onEdit = vi.fn(); const onDelete = vi.fn();
    const out = renderToStaticMarkup(<PaymentMenuItems close={close} onEdit={onEdit} onDelete={onDelete} />);
    expect(out).toContain('Edit payment');
    expect(out).toMatch(/text-bad-text[^>]*>.*Delete payment/s);
    const tree = PaymentMenuItems({ close, onEdit, onDelete });
    button(tree, 'Edit payment').props.onClick();
    expect(close).toHaveBeenCalledTimes(1); expect(onEdit).toHaveBeenCalledTimes(1); expect(onDelete).not.toHaveBeenCalled();
    button(tree, 'Delete payment').props.onClick();
    expect(onDelete).toHaveBeenCalledTimes(1);
  });

  it('leaves Delete out of the menu when deleting is not allowed', () => {
    expect(renderToStaticMarkup(<PaymentMenuItems canDelete={false} close={() => {}} onEdit={() => {}} onDelete={() => {}} />)).not.toContain('Delete payment');
  });
});

describe('Edit payment', () => {
  const view = (over = {}) => EditPaymentView({
    target, clientName: 'Shop One', cur: '₹', balance: 12400, canDelete: true,
    form: { amount: '2500', date: '2026-11-02', method: 'CASH', notes: 'paid by hand' }, setField: () => {},
    problem: '', busy: false, failure: null, onSave: vi.fn(), onAskDelete: vi.fn(), onClose: vi.fn(), ...over,
  });

  it('offers the same method values the record-payment flow sends, plus Card', () => {
    const recorded = METHODS.map(([v]) => v);
    expect(EDIT_METHODS.map(([v]) => v).filter(v => v !== 'CARD').sort()).toEqual([...recorded].sort());
    expect(EDIT_METHODS.map(([, l]) => l)).toEqual(['Cash', 'UPI', 'Bank', 'Card', 'Cheque']);
  });

  it('sends amount, date, method and note when all four change', () => {
    expect(editPatch(target, { amount: '4500', date: '2026-11-03', method: 'UPI', notes: 'ref 1' }))
      .toEqual({ amount: 4500, date: '2026-11-03', method: 'UPI', notes: 'ref 1' });
  });

  it('sends only the amount when nothing else changed, as the old dialog did', () => {
    expect(editPatch(target, { amount: '3000', date: '2026-11-02', method: 'CASH', notes: 'paid by hand' })).toEqual({ amount: 3000 });
  });

  it('saving calls editClientPayment once with the payment id and the changes', async () => {
    const editClientPayment = vi.fn(async () => ({ success: true }));
    const guard = { current: false }; const onDone = vi.fn();
    const patch = editPatch(target, { amount: '4500', date: '2026-11-03', method: 'UPI', notes: 'ref 1' });
    await Promise.all([
      runPaymentWrite(() => editClientPayment('p1', patch), { guard, onDone }),
      runPaymentWrite(() => editClientPayment('p1', patch), { guard, onDone }),
    ]);
    expect(editClientPayment).toHaveBeenCalledTimes(1);
    expect(editClientPayment).toHaveBeenCalledWith('p1', { amount: 4500, date: '2026-11-03', method: 'UPI', notes: 'ref 1' });
    expect(onDone).toHaveBeenCalledTimes(1);
  });

  it('refuses a zero amount and an empty date in plain words', () => {
    expect(editProblem({ amount: '0', date: '2026-11-02' })).toBe('Enter an amount above zero.');
    expect(editProblem({ amount: '', date: '2026-11-02' })).toBe('Enter an amount above zero.');
    expect(editProblem({ amount: '10', date: '' })).toBe('Pick a date.');
    expect(editProblem({ amount: '10', date: '2026-11-02' })).toBe('');
  });

  it('shows the title, the four fields and what the client owes after', () => {
    const tree = view();
    expect(tree.props.title).toBe('Edit payment');
    expect(tree.props.subtitle).toContain('by Cash · now ₹3,000');
    const out = inside(tree);
    ['Amount', 'Date', 'Method', 'Note', 'Cash', 'UPI', 'Bank', 'Card', 'Cheque', 'Cancel', 'Save changes', 'Delete payment'].forEach(w => expect(out).toContain(w));
    // owes after = balance now + old amount - new amount
    expect(out).toContain('Shop One owes after');
    expect(out).toContain('₹12,900');
    expect(out).toContain('now ₹12,400');
  });

  it('hides the owes-after line when the balance is not known, and Delete when not allowed', () => {
    const out = inside(view({ balance: null, canDelete: false }));
    expect(out).not.toContain('owes after');
    expect(out).not.toContain('Delete payment');
  });

  it('Save runs the save, and Delete payment hands over to the delete dialog without deleting', () => {
    const onSave = vi.fn(); const onAskDelete = vi.fn();
    const tree = view({ onSave, onAskDelete });
    button(tree, 'Save changes').props.onClick();
    expect(onSave).toHaveBeenCalledTimes(1);
    button(tree, 'Delete payment').props.onClick();
    expect(onAskDelete).toHaveBeenCalledTimes(1);
  });

  it('a save that may have gone through keeps Save and Delete disabled and never says "Not saved"', () => {
    const tree = view({ failure: new TypeError('Failed to fetch') });
    expect(mayHaveSaved(new TypeError('Failed to fetch'))).toBe(true);
    expect(button(tree, 'Save changes').props.disabled).toBe(true);
    expect(button(tree, 'Delete payment').props.disabled).toBe(true);
    const out = inside(tree);
    expect(out).toContain('Couldn&#x27;t confirm this change');
    expect(out).not.toContain('Not saved');
  });
});

describe('Delete this payment?', () => {
  const view = (over = {}) => DeletePaymentView({
    target, clientName: 'Shop One', cur: '₹', balance: 12400, busy: false, failure: null,
    onConfirm: vi.fn(), onClose: vi.fn(), ...over,
  });

  it('says what happens, with the payment, owes after and the cash book line', () => {
    const out = inside(view());
    expect(out).toContain('Delete this payment?');
    expect(out).toContain('The ₹3,000 cash payment from Shop One is removed.');
    expect(out).toContain('Their bills and balance are worked out again');
    expect(out).toContain('cash book');
    expect(out).toContain('₹3,000 · Cash · ');
    expect(out).toContain('Shop One owes after');
    expect(out).toContain('₹15,400');
    expect(out).toContain('now ₹12,400');
    expect(out).toContain('− ₹3,000');
    expect(out).toContain('entry removed');
    expect(out).toContain('To bring it back, record the payment again.');
    expect(out).not.toMatch(/\bHis\b/);
  });

  it('for a UPI payment talks about your accounts, with no cash book line; no balance, no owes-after line', () => {
    const out = inside(view({ target: { ...target, method: 'UPI', methodLabel: 'UPI' }, balance: null }));
    expect(out).toContain('The ₹3,000 UPI payment from Shop One is removed.');
    expect(out).toContain('the entry in your accounts is removed too');
    expect(out).not.toContain('Cash book');
    expect(out).not.toContain('owes after');
  });

  it('Keep it closes and calls nothing else', () => {
    const onConfirm = vi.fn(); const onClose = vi.fn();
    button(view({ onConfirm, onClose }), 'Keep it').props.onClick();
    expect(onClose).toHaveBeenCalledTimes(1);
    expect(onConfirm).not.toHaveBeenCalled();
  });

  it('Delete payment confirms, and the delete runs once however fast it is clicked', async () => {
    const onConfirm = vi.fn();
    button(view({ onConfirm }), 'Delete payment').props.onClick();
    expect(onConfirm).toHaveBeenCalledTimes(1);

    const deleteClientPayment = vi.fn(async () => ({ success: true }));
    const guard = { current: false }; const onDone = vi.fn();
    await Promise.all([1, 2, 3].map(() => runPaymentWrite(() => deleteClientPayment('p1'), { guard, onDone, noun: 'delete' })));
    expect(deleteClientPayment).toHaveBeenCalledTimes(1);
    expect(deleteClientPayment).toHaveBeenCalledWith('p1');
    expect(onDone).toHaveBeenCalledTimes(1);
  });

  it('a refused delete keeps the dialog open with the server\'s own reason', async () => {
    const onFail = vi.fn(); const onDone = vi.fn();
    vi.spyOn(console, 'error').mockImplementation(() => {});
    await runPaymentWrite(async () => ({ success: false, error: { message: 'permission denied for table client_payments' } }), { onFail, onDone, noun: 'delete' });
    expect(onDone).not.toHaveBeenCalled();
    const reason = onFail.mock.calls[0][0];
    const out = inside(view({ failure: reason }));
    expect(out).toContain('Not saved');
    expect(out).toContain('permission denied for table client_payments');

    // A thrown error is not swallowed either.
    const onFail2 = vi.fn();
    await runPaymentWrite(async () => { throw new Error('row is locked'); }, { onFail: onFail2, noun: 'delete' });
    expect(String(onFail2.mock.calls[0][0].message)).toBe('row is locked');
  });

  it('a delete that may have gone through disables Delete payment and offers a re-read', () => {
    const tree = view({ failure: new TypeError('Failed to fetch'), onReread: () => {} });
    expect(button(tree, 'Delete payment').props.disabled).toBe(true);
    const out = inside(tree);
    expect(out).toContain('Couldn&#x27;t confirm this delete');
    expect(out).toContain('Check again');
    expect(out).not.toContain('Not saved');
  });
});

describe('the owes-after figure', () => {
  it('is balance now + old amount - new amount, and only when the balance is known', () => {
    expect(owesAfter(12400, 5000, 4500)).toBe(12900);
    expect(owesAfter(12400, 3000, 0)).toBe(15400);
    expect(owesAfter(null, 5000, 4500)).toBeNull();
    expect(knownBalance({ outstanding_balance: 0 })).toBe(0);
    expect(knownBalance({ outstanding_balance: '1200.50' })).toBe(1200.5);
    expect(knownBalance({})).toBeNull();
    expect(knownBalance({ outstanding_balance: null })).toBeNull();
  });
});
