import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

// Dialogs draw through a portal; in this DOM-less suite they render in place.
vi.mock('../ui/Dialog', () => ({
  default: ({ open, header, title, subtitle, children, footer }) => (open
    ? <div data-dialog="">{header}{title ? <h3>{title}</h3> : null}{subtitle ? <p>{subtitle}</p> : null}{children}{footer}</div> : null),
}));
vi.mock('../../lib/supabase', () => ({ supabase: {}, restRpc: vi.fn() }));

globalThis.React = React;
const { default: ReturnSettle } = await import('../../pages/sales/components/ReturnSettle');
const { DeleteRefundView } = await import('./DeleteRefundDialog');
const { default: RefundRefusalDialog } = await import('./RefundRefusalDialog');
const { RefundRowMenu } = await import('./RefundParts');
const { default: PayBackCreditDialog } = await import('./PayBackCreditDialog');
const { settleState, startingMethod } = await import('../../lib/clientRefund');

/**
 * Cash return and refund, board by board (mockup cash-refund.html). No
 * browser here: each board's markup is rendered and read as text, and a
 * button's own onClick is called -- the same function a click runs.
 */
const plain = (html) => html.replace(/<[^>]+>/g, ' ').replace(/&#x27;/g, "'").replace(/&amp;/g, '&').replace(/\s+/g, ' ').trim();
const html = (el) => renderToStaticMarkup(el);
const text = (el) => plain(html(el));

const walk = (node, out = []) => {
  if (Array.isArray(node)) { node.forEach((n) => walk(n, out)); return out; }
  if (!node || typeof node !== 'object' || !node.props) return out;
  out.push(node);
  ['children', 'header', 'footer'].forEach((k) => walk(node.props[k], out));
  return out;
};
const textOf = (node) => {
  if (node === null || node === undefined || typeof node === 'boolean') return '';
  if (typeof node === 'string' || typeof node === 'number') return String(node);
  if (Array.isArray(node)) return node.map(textOf).join('');
  return textOf(node.props?.children);
};

const settle = (over = {}) => {
  const p = {
    walkIn: false, value: 1180, state: settleState({ online: true, canRefund: true, value: 1180, limit: 760, salePaid: 5600 }),
    choice: 'back', onChoice: vi.fn(), method: 'UPI', onMethod: vi.fn(), amount: '760', onAmount: vi.fn(),
    limit: 760, owingOn: ['INV-0388'], clientName: 'Test Client', balance: 420, ...over,
  };
  return <ReturnSettle {...p} />;
};

describe('Web 1: return dialog, settle section', () => {
  it('client owes elsewhere: both cards, "Up to" the server\'s most, and the breakdown', () => {
    const t = text(settle());
    expect(t).toContain('How do you settle this? New');
    expect(t).toContain('Keep as credit on their account Used against their next bill');
    expect(t).toContain('Give money back now Up to ₹760');
    expect(t).toContain('This return ₹1,180');
    expect(t).toContain('First clears what they still owe on INV-0388 −₹420');
    expect(t).toContain('Paid back now by UPI ₹760');
    expect(t).not.toContain('can go back. Lower the amount');
  });
  it('paid bill, full refund: no cleared line', () => {
    const t = text(settle({ value: 860, limit: 860, amount: '860', method: 'CASH', owingOn: [],
      state: settleState({ online: true, canRefund: true, value: 860, limit: 860, salePaid: 860 }) }));
    expect(t).toContain('Paid back now in cash ₹860');
    expect(t).not.toContain('First clears');
  });
  it('paid bill, part refund: the rest stays as credit', () => {
    const t = text(settle({ value: 860, limit: 860, amount: '500', method: 'CASH', owingOn: [],
      state: settleState({ online: true, canRefund: true, value: 860, limit: 860, salePaid: 860 }) }));
    expect(t).toContain('Stays as credit on their account ₹360');
  });
  it('partly paid bill: clears its own debt first (Phone 6 rule on web)', () => {
    const t = text(settle({ value: 1000, limit: 200, amount: '200', method: 'CASH', owingOn: ['INV-0420'],
      state: settleState({ online: true, canRefund: true, value: 1000, limit: 200, salePaid: 1200 }) }));
    expect(t).toContain('First clears what they still owe on INV-0420 −₹800');
    expect(t).toContain('Paid back now in cash ₹200');
  });
  it('over the most: the field goes red, one red line, the Use link', () => {
    const h = html(settle({ amount: '1000' }));
    expect(plain(h)).toContain('Only ₹760 can go back. Lower the amount.');
    expect(plain(h)).toContain('Use ₹760');
    expect(h).toContain('aria-invalid="true"');
  });
  it('Keep as credit chosen: no amount, no breakdown', () => {
    const h = html(settle({ choice: 'credit' }));
    expect(h).not.toContain('refund-breakdown');
    expect(h).not.toContain('ret-refund-amount');
  });
  it('unpaid bill: no money-back choice, one fixed result and why', () => {
    const t = text(settle({ value: 640, limit: 0, balance: 6400, state: settleState({ online: true, canRefund: true, value: 640, limit: 0, salePaid: 0 }) }));
    expect(t).toContain('Take it off what they owe');
    expect(t).toContain('Owes you ₹6,400 ₹5,760');
    expect(t).toContain('No money to give back: this bill has not been paid yet.');
    expect(t).not.toContain('Give money back now');
  });
  it('offline: Give money back now is there but off, with the reason; Keep as credit still works', () => {
    const h = html(settle({ choice: 'credit', state: settleState({ online: false, canRefund: true, value: 1180, limit: 760 }) }));
    expect(h).toContain('giveback-unavailable');
    expect(plain(h)).toMatch(/Give money back now .*needs a connection/);
    expect(plain(h)).toContain('Keep as credit on their account');
  });
  it('limit read failed: the reason and Try again', () => {
    const onRetryLimit = vi.fn();
    const h = html(settle({ choice: 'credit', onRetryLimit, state: settleState({ online: true, canRefund: true, value: 1180, limitError: 'Failed to fetch' }) }));
    expect(plain(h)).toContain('Try again');
  });
  it('a press on a card chooses it', () => {
    const onChoice = vi.fn();
    const tree = ReturnSettle({ walkIn: false, value: 1180, state: settleState({ online: true, canRefund: true, value: 1180, limit: 760, salePaid: 5600 }),
      choice: 'credit', onChoice, method: 'CASH', onMethod: vi.fn(), amount: '', onAmount: vi.fn(), limit: 760 });
    const cards = walk(tree).filter((n) => n.props?.title === 'Give money back now');
    cards[0].props.onClick();
    expect(onChoice).toHaveBeenCalledWith('back');
  });
});

describe('Web 6: walk-in return', () => {
  it('Money back: Paid with starts on how the bill was paid, amount fixed to the return value', () => {
    const method = startingMethod({ paymentMethod: 'UPI' });
    const h = html(settle({ walkIn: true, value: 420, method }));
    const t = plain(h);
    expect(t).toContain('Money back');
    expect(t).toContain('Goes back to the customer ₹420');
    expect(t).toContain('A walk-in has no account to keep credit on, so the full return value goes back.');
    expect(t).not.toContain('How do you settle this');
    expect(h).not.toContain('<input');
  });
});

describe('Web 3: the refund row menu', () => {
  const refund = { id: 'RFD-1', amount: 1500, method: 'CASH', date: '2026-12-13', client_id: 'C1' };
  const menuText = (isOwner) => {
    const tree = RefundRowMenu({ refund, isOwner, onPrint: vi.fn(), onShare: vi.fn(), onDelete: vi.fn() });
    const menu = walk(tree).find((n) => typeof n.props?.children === 'function');
    return textOf(menu.props.children(() => {}));
  };
  it('owner: Print slip, Share slip, Delete refund and the rule', () => {
    const t = menuText(true);
    expect(t).toContain('Print slip');
    expect(t).toContain('Share slip');
    expect(t).toContain('Delete refund');
    expect(t).toContain('A refund cannot be changed. Delete it and enter it again. Owner only.');
  });
  it('staff: no Delete refund, the ask-the-owner line', () => {
    const t = menuText(false);
    expect(t).not.toContain('Delete refund');
    expect(t).toContain('Only the owner can delete a refund. Ask them if this one is wrong.');
  });
});

describe('Web 4: delete a refund', () => {
  const refund = { id: 'RFD-1', amount: 1500, method: 'CASH', date: '2026-12-13', client_id: 'C1' };
  it('says what moves, red Delete refund, owner only', () => {
    const h = html(<DeleteRefundView refund={refund} clientName="Test Client" cur="₹" onConfirm={vi.fn()} onClose={vi.fn()} />);
    const t = plain(h);
    expect(t).toContain('Delete this refund?');
    expect(t).toContain('Refund paid ₹1,500 · Cash');
    expect(t).toContain('comes off the cash book');
    expect(t).toContain('Test Client has ₹1,500.00 in advance with you again.');
    expect(t).toContain('Delete refund');
    expect(t).toContain('Only the owner sees this.');
  });
  it('unconfirmed delete: never "Not saved", offers a re-read', () => {
    const t = text(<DeleteRefundView refund={refund} clientName="Test Client" cur="₹" failure={new TypeError('Failed to fetch')} onConfirm={vi.fn()} onClose={vi.fn()} onReread={vi.fn()} />);
    expect(t).not.toMatch(/not saved/i);
    expect(t).toMatch(/may have/i);
  });
});

describe('Web 5: refusal on void / undo', () => {
  const info = { what: 'undo', refund: { id: 'RFD-CRN-1', amount: 760, method: 'UPI', date: '2026-12-13' }, saleRef: 'A41F', clientName: 'Test Client' };
  it('owner: Close and Delete the refund first', () => {
    const onDeleteFirst = vi.fn();
    const tree = RefundRefusalDialog({ info, isOwner: true, onDeleteFirst, onClose: vi.fn() });
    const t = plain(html(tree));
    expect(t).toContain('This return has a refund');
    expect(t).toContain('₹760 was paid back by UPI to Test Client');
    expect(t).toContain('After the refund is deleted, Undo works as today.');
    const btn = walk(tree).find((n) => textOf(n) === 'Delete the refund first' && n.props.onClick);
    btn.props.onClick();
    expect(onDeleteFirst).toHaveBeenCalledWith(info);
  });
  it('staff: Close only, ask the owner', () => {
    const t = text(<RefundRefusalDialog info={info} isOwner={false} onClose={vi.fn()} />);
    expect(t).not.toContain('Delete the refund first');
    expect(t).toContain('Ask the owner to delete the refund.');
  });
  it('void wording', () => {
    const t = text(<RefundRefusalDialog info={{ ...info, what: 'void' }} isOwner onClose={vi.fn()} />);
    expect(t).toContain('Sale #A41F has a refund');
  });
});

describe('Web 2: Pay back credit dialog', () => {
  it('opens asking the server what is held, Cash/Bank/UPI, the statement line', () => {
    const t = text(<PayBackCreditDialog open client={{ id: 'C1', name: 'Test Client', outstanding_balance: -1500 }}
      readLimit={vi.fn(async () => ({ limit: 1500 }))} payBack={vi.fn()} onClose={vi.fn()} />);
    expect(t).toContain('Pay back credit');
    expect(t).toContain('Checking how much they hold…');
    expect(t).toMatch(/Cash Bank UPI/);
    expect(t).toContain('Shows on their statement and in the cash book.');
  });
  it('closed: nothing drawn', () => {
    expect(html(<PayBackCreditDialog open={false} client={{ id: 'C1' }} onClose={vi.fn()} />)).toBe('');
  });
});
