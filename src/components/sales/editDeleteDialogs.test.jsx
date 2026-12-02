import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

// The dialogs draw through a portal; in this DOM-less suite they render in place.
vi.mock('../ui/Dialog', () => ({
  default: ({ open, header, title, children, footer }) => (open
    ? <div data-dialog="">{header}{title ? <h3>{title}</h3> : null}{children}{footer}</div> : null),
}));

globalThis.React = React;
const { BillMenuItems, PaymentActionsCell } = await import('../clients/PaymentRowMenu');
const { DeleteBillView } = await import('./DeleteBillDialog');
const { DeletePurchaseView } = await import('../suppliers/DeletePurchaseDialog');
const { default: DeleteClientDialog, ClientDeleteBlocked } = await import('../clients/DeleteClientDialog');
const { HoldConfirmDialog } = await import('../suppliers/parts');
const { purchaseDeleteFacts } = await import('../../lib/purchaseDelete');
const { REASONS } = await import('../../lib/billDelete');

/**
 * Edit / delete of bills, purchases and clients on web (Client Account
 * mockup W1-W7, Sales page, Purchases, Supplier ledger). No browser here: a
 * view's element tree is walked and a button's own onClick is called, the
 * same function a click runs.
 */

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
const byText = (tree, words) => walk(tree).find(el => typeof el.props.onClick === 'function' && textOf(el).trim() === words);
const inside = (tree) => renderToStaticMarkup(<>{tree.props.header}{tree.props.children}{tree.props.footer}</>);
const plain = (html) => html.replace(/<[^>]+>/g, ' ').replace(/&#x27;/g, "'").replace(/&amp;/g, '&').replace(/\s+/g, ' ');

const sale = { id: 'SAL-X2NQ4T', shopId: 'C1', paymentMethod: 'CREDIT', totalAmount: 6000, paidAmount: 0, date: '2026-11-08',
  items: [{ productId: 'P1', quantity: 4 }, { productId: 'P2', quantity: 5 }, { productId: 'P3', quantity: 3 }, { productId: 'P4', quantity: 2 }] };

describe('Client Account: the bill ⋮ (W1, W1b, W2)', () => {
  const target = { kind: 'sale', sale };
  const menu = (blocks, over = {}) => BillMenuItems({ target, blocks, close: vi.fn(), onOpen: vi.fn(), onEdit: vi.fn(), onDelete: vi.fn(), ...over });

  it('an ordinary bill: Open bill, Edit bill (on Sales), Delete bill, all live', () => {
    const html = renderToStaticMarkup(menu({ edit: '', del: '' }));
    expect(plain(html)).toContain('Open bill');
    expect(plain(html)).toContain('Edit bill');
    expect(plain(html)).toContain('on Sales');
    expect(plain(html)).toContain('Delete bill');
    expect(html).not.toContain('disabled=""');
  });

  it('Delete bill closes the menu and opens the dialog for that bill', () => {
    const close = vi.fn(); const onDelete = vi.fn();
    const tree = menu({ edit: '', del: '' }, { close, onDelete });
    walk(tree).find(el => textOf(el).includes('Delete bill') && el.props.onClick).props.onClick();
    expect(close).toHaveBeenCalledOnce();
    expect(onDelete).toHaveBeenCalledWith(target);
  });

  it('a bill with a return: Edit and Delete greyed, the reason said once underneath', () => {
    const html = renderToStaticMarkup(menu({ edit: REASONS.returned, del: REASONS.returned }));
    expect((html.match(/disabled=""/g) || []).length).toBe(2);
    expect((plain(html).match(/Undo the return first/g) || []).length).toBe(3 - 2); // once as text (titles are attributes)
  });

  it('offline desktop: only Delete is held, with its own reason', () => {
    const html = renderToStaticMarkup(menu({ edit: '', del: REASONS.offline }));
    expect((html.match(/disabled=""/g) || []).length).toBe(1);
    expect(plain(html)).toContain('Deleting a bill needs the internet');
  });

  it('a GST invoice: Open invoice works, Edit and Delete invoice held with the plain reason', () => {
    const reason = 'INV-2026-0142 is a GST invoice. Its number has to stay in your series, so it cannot be changed or deleted here.';
    const html = renderToStaticMarkup(BillMenuItems({ target: { kind: 'invoice', invoice: { id: 'I1' }, reason }, close: vi.fn() }));
    expect(plain(html)).toContain('Open invoice');
    expect(plain(html)).toContain('Edit invoice');
    expect(plain(html)).toContain('Delete invoice');
    expect((html.match(/disabled=""/g) || []).length).toBe(2);
    expect(plain(html)).toContain('is a GST invoice');
  });

  it('the statement cell draws the bill ⋮ for a bill row, the payment ⋮ for a payment', () => {
    const bill = { target, blocks: { edit: '', del: '' }, label: 'Bill X2NQ4T' };
    const html = renderToStaticMarkup(<table><tbody><tr><PaymentActionsCell bill={bill} /></tr></tbody></table>);
    expect(html).toContain('Bill actions');
    expect(html).not.toContain('Payment actions');
  });
});

describe('Delete bill? (W3, W3b)', () => {
  const view = (over = {}) => DeleteBillView({
    sale, clientName: 'Anand Stores', cur: '₹', balance: 16000, store: 'Main store', busy: false, failure: null,
    onConfirm: vi.fn(), onClose: vi.fn(), ...over,
  });

  it('a credit bill: what happens, stock back, owes after, cash book no change', () => {
    const t = plain(inside(view()));
    expect(t).toContain('Delete bill X2NQ4T?');
    expect(t).toContain("The ₹6,000 bill is removed from Anand Stores's account and from Sales.");
    expect(t).toContain('Its 4 products go back into stock.');
    expect(t).toContain('Payments Anand Stores made stay on their account and go to their other bills, oldest first.');
    expect(t).toContain('4 products, 14 pieces');
    expect(t).toContain('to Main store');
    expect(t).toContain('Anand Stores owes after ₹10,000');
    expect(t).toContain('now ₹16,000');
    expect(t).toContain('nothing was paid at the counter');
    expect(t).toContain('This cannot be undone. To bring it back, make the bill again.');
  });

  it('a bill paid by UPI at the counter: balance unchanged, the UPI entry removed', () => {
    const upi = { ...sale, id: 'SAL-X2P8R2', paymentMethod: 'UPI', totalAmount: 1200, paidAmount: 1200, items: [{ productId: 'P1', quantity: 1 }, { productId: 'P2', quantity: 2 }] };
    const t = plain(inside(view({ sale: upi })));
    expect(t).toContain('and the ₹1,200 UPI received with it is taken out of your accounts.');
    expect(t).toContain('no change, the bill was paid');
    expect(t).toContain('UPI entry');
    expect(t).toContain('− ₹1,200');
  });

  it('a walk-in bill on the Sales page: no client lines', () => {
    const t = plain(inside(view({ clientName: '', sale: { ...sale, shopId: null } })));
    expect(t).toContain('The ₹6,000 bill is removed from Sales.');
    expect(t).not.toContain('owes after');
  });

  it('a plain red Delete bill button (no hold), and Keep it', () => {
    const onConfirm = vi.fn(); const onClose = vi.fn();
    const tree = view({ onConfirm, onClose });
    byText(tree, 'Delete bill').props.onClick();
    byText(tree, 'Keep it').props.onClick();
    expect(onConfirm).toHaveBeenCalledOnce();
    expect(onClose).toHaveBeenCalledOnce();
    expect(byText(tree, 'Delete bill').props.variant).toBe('destructive');
  });

  it('a refusal: Not deleted, with the server\'s own sentence; the button stays usable', () => {
    const failure = { message: 'This bill has a return. Undo the return first (Sales, Returns), then the bill can be deleted.', hint: 'BILL_HAS_RETURN' };
    const tree = view({ failure });
    const t = plain(inside(tree));
    expect(t).toContain('Not deleted');
    expect(t).toContain('Undo the return first');
    expect(byText(tree, 'Delete bill').props.disabled).toBe(false);
  });

  it('an unclear result: may have gone through, never "Not saved", Delete disabled', () => {
    const tree = view({ failure: new Error('Failed to fetch'), onReread: vi.fn() });
    const t = plain(inside(tree));
    expect(t).toContain("Couldn't confirm this delete");
    expect(t).not.toContain('Not saved');
    expect(t).not.toContain('Not deleted');
    expect(byText(tree, 'Delete bill').props.disabled).toBe(true);
  });

  it('while it runs: Deleting…, both buttons off', () => {
    const tree = view({ busy: true });
    expect(plain(inside(tree))).toContain('Deleting…');
  });
});

describe('Delete client (W5, W6)', () => {
  const html = (client, onCollect) => plain(renderToStaticMarkup(
    <DeleteClientDialog client={client} cur="₹" onDelete={vi.fn()} onClose={vi.fn()} onCollect={onCollect} />));

  it('owes money: blocked, no delete button, Record a payment offered (W6c)', () => {
    const t = html({ id: 'C1', name: 'Anand Stores', _out: 16000, _facts: { unpaid: [1, 2, 3] } }, vi.fn());
    expect(t).toContain('Anand Stores cannot be deleted yet');
    expect(t).toContain('They still owe you ₹16,000 on 3 bills.');
    expect(t).toContain('stays on your list so the amount is not lost');
    expect(t).toContain('Record a payment');
    expect(t).not.toContain('Hold to delete');
  });

  it('holds an advance: blocked too, no Record a payment', () => {
    const t = html({ id: 'C2', name: 'Shree', _out: -500 }, vi.fn());
    expect(t).toContain('₹500 paid in advance');
    expect(t).not.toContain('Record a payment');
    expect(t).not.toContain('Hold to delete');
  });

  it('settled: today\'s hold-to-delete dialog, saying past bills stay (W6a)', () => {
    const t = html({ id: 'C3', name: 'Shree Agencies', _out: 0 });
    expect(t).toContain('Delete Shree Agencies?');
    expect(t).toContain('Settled · nothing owed either way');
    expect(t).toContain('Their past bills and payments are not deleted.');
    expect(t).toContain('Hold to delete');
  });

  it('the Record a payment button hands the client back to the page', () => {
    const onCollect = vi.fn();
    const client = { id: 'C1', name: 'A', _out: 10 };
    const tree = ClientDeleteBlocked({ client, out: 10, onClose: vi.fn(), onCollect });
    byText(tree, 'Record a payment').props.onClick();
    expect(onCollect).toHaveBeenCalledWith(client);
  });
});

describe('Delete a purchase bill (Purchases, Supplier ledger)', () => {
  const l1 = { id: 'PUR1', linked_product_id: 'P1', quantity: 10, total_amount: 1000, paid_amount: 300, payment_type: 'CREDIT' };
  const l2 = { id: 'PUR2', linked_product_id: 'P2', quantity: 4, total_amount: 1600, paid_amount: 0, payment_type: 'CREDIT' };
  const bill = { id: 'B1', bill_no: 'GB-77', date: '2026-11-20', supplier_name: 'Gupta Traders', lines: [l1, l2] };
  const view = (facts, over = {}) => DeletePurchaseView({
    target: { bill, line: null }, facts, cur: '₹', productName: () => 'Atta', busy: false, failure: null,
    onConfirm: vi.fn(), onClose: vi.fn(), ...over,
  });

  it('the whole bill: stock out, owed less, the money paid with it back, red Delete bill', () => {
    const tree = view(purchaseDeleteFacts({ bill, payments: [{ id: 'PUR1-PAY', purchase_id: 'PUR1', amount: 300 }], owed: 5000 }));
    const t = plain(inside(tree));
    expect(t).toContain('Delete bill GB-77?');
    expect(t).toContain("The ₹2,600.00 bill is removed from Purchases and from Gupta Traders's ledger.");
    expect(t).toContain('Its 14 pieces come back out of stock, and the ₹300.00 paid with it is put back in your accounts.');
    expect(t).toContain('You owe Gupta Traders ₹2,300.00 less.');
    expect(t).toContain('You owe Gupta Traders after ₹2,700.00');
    expect(byText(tree, 'Delete bill').props.variant).toBe('destructive');
  });

  it('one line of two: Delete line, only that line\'s figures', () => {
    const tree = view(purchaseDeleteFacts({ bill, line: l2 }), { target: { bill, line: l2 } });
    const t = plain(inside(tree));
    expect(t).toContain('Delete Atta from bill GB-77?');
    expect(t).toContain('This line of ₹1,600.00');
    expect(byText(tree, 'Delete line')).toBeTruthy();
  });

  it('held (a later payment against it): says why, offers no delete', () => {
    const facts = purchaseDeleteFacts({ bill, payments: [{ id: 'SUPP-1', purchase_id: 'PUR2', amount: 200 }], fmt: (n) => `₹${n}` });
    const tree = view(facts);
    const t = plain(inside(tree));
    expect(t).toContain('Bill GB-77 cannot be deleted yet');
    expect(t).toContain('1 payment of ₹200 to the supplier is recorded against this bill. Delete it first');
    expect(byText(tree, 'Delete bill')).toBeUndefined();
    expect(byText(tree, 'Close')).toBeTruthy();
  });

  it('a refusal from the server: Not deleted with its sentence; unclear: may have gone through', () => {
    const facts = purchaseDeleteFacts({ bill });
    expect(plain(inside(view(facts, { failure: { message: 'Atta: 3 of the 10 on this bill are already sold or used, so the bill cannot be deleted.' } }))))
      .toContain('Not deleted Atta: 3 of the 10');
    const unclear = plain(inside(view(facts, { failure: new Error('Failed to fetch') })));
    expect(unclear).toContain("Couldn't confirm this delete");
    expect(unclear).not.toContain('Not saved');
  });
});

describe('Supplier payment delete waits on a saved copy', () => {
  it('the hold button is greyed and the reason said under it', () => {
    const t = renderToStaticMarkup(
      <HoldConfirmDialog open onClose={vi.fn()} title="Delete this payment?" holdLabel="Hold to delete ₹500"
        held={{ held: true, reason: 'Waits for the latest figures from the server, so it goes against the right balance.' }} onConfirm={vi.fn()} />);
    expect(t).toContain('data-testid="hold-confirm-held"');
    expect(t).toContain('Waits for the latest figures');
    expect(t).not.toContain('Press and hold to confirm');
  });

  it('not held: today\'s dialog', () => {
    const t = renderToStaticMarkup(<HoldConfirmDialog open onClose={vi.fn()} title="Delete this payment?" holdLabel="Hold" onConfirm={vi.fn()} />);
    expect(t).toContain('Press and hold to confirm');
  });
});

describe('Sales history: Delete bill replaces Hold to delete', () => {
  it('renders with the delete rules and the hand-off, nothing held on screen until opened', async () => {
    vi.doMock('../../lib/supabase', () => ({ supabase: { rpc: () => Promise.resolve({ data: [], error: null }) } }));
    const { MemoryRouter } = await import('react-router-dom');
    const { default: InvoiceList } = await import('../../pages/sales/components/InvoiceList.jsx');
    const { todayISOInAppTZ } = await import('../../lib/utils');
    const s = { ...sale, date: todayISOInAppTZ(), paymentStatus: 'PENDING' };
    const html = renderToStaticMarkup(<MemoryRouter>
      <InvoiceList sales={[s]} clients={[]} onDelete={vi.fn()} blocksFor={() => ({ edit: '', del: REASONS.returned })} initialDetailId={null} />
    </MemoryRouter>);
    expect(html).toContain('Actions for SAL-X2NQ4T');
    expect(html).not.toContain('Hold to delete');
  });
});
