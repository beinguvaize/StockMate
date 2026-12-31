import React, { useEffect, useRef, useState } from 'react';
import { Trash2, Clock } from 'lucide-react';
import Dialog from '../ui/Dialog';
import { Button } from '../ui/button';
import WriteFailure from '../invoices/WriteFailure';
import { classifyWrite } from '../../lib/serverReach';
import { purchaseDeleteFacts } from '../../lib/purchaseDelete';
import { billNoAll, billNoShort } from '../../lib/billNumbers';
import { runPaymentWrite } from '../clients/paymentActions';
import { fmtDate } from '../../pages/purchases/lib/register';
import { money } from './parts';

/**
 * Delete a purchase bill, or one line of it. Same layout and wording rules as
 * Delete bill (sales) and Delete this payment?: red bin, one plain paragraph,
 * a details box, "Keep it" and a red button. Deleting is delete_purchase
 * (server: stock out, batch closed, supplier balance and the bill's own cash
 * entries taken back). When it cannot go (a payment, credit note or return
 * against it, no permission, saved copy, offline) the dialog says why and
 * offers no delete. A refusal shows the server's sentence; an unclear result
 * says it may have gone through, never "Not saved".
 *
 *   target  { bill, line }   line null = the whole bill
 *   owed    what the shop owes the supplier now, when known (display only)
 *   deletePurchase  (id, { wholeBill }) => { success, error }
 */
export default function DeletePurchaseDialog({ target, cur = '₹', owed = null, productName = () => '',
  payments, returns, canEdit = true, hold = null, offline = false, deletePurchase, onDone, onClose, onReread }) {
  const open = !!target;
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState(null);
  const inFlight = useRef(false);
  useEffect(() => {
    if (!open) return;
    setBusy(false); setFailure(null); inFlight.current = false;
  }, [open, target?.bill?.id, target?.line?.id]);
  if (!open) return null;

  const f = purchaseDeleteFacts({ bill: target.bill, line: target.line, payments, returns, owed, canEdit, hold, offline, fmt: (n) => money(n, cur) });
  const id = target.line?.id || target.bill.lines[0]?.id;
  const confirm = () => runPaymentWrite(() => deletePurchase(id, { wholeBill: f.wholeBill }), {
    guard: inFlight, noun: 'delete',
    onStart: () => { setBusy(true); setFailure(null); },
    onFail: setFailure,
    onDone: (res) => onDone?.(target, res, f),
    onSettle: () => setBusy(false),
  });

  return (
    <DeletePurchaseView target={target} facts={f} cur={cur} productName={productName} busy={busy} failure={failure}
      onConfirm={confirm} onClose={onClose}
      onReread={onReread ? async () => { await onReread(); onClose(); } : undefined} />
  );
}

export function DeletePurchaseView({ target, facts: f, cur, productName, busy, failure, onConfirm, onClose, onReread }) {
  const b = target.bill;
  const unconfirmed = !!failure && classifyWrite(failure).maySaved;
  const refused = !!failure && !unconfirmed;
  const supplier = b.supplier_name || 'the supplier';
  const oneLine = target.line && !f.wholeBill;
  // Every number that goes with the whole bill; one line's bill is only named.
  const ref = (oneLine ? billNoShort(b) : billNoAll(b)) || `#${String(b.id || '').slice(-8).toUpperCase()}`;
  const title = oneLine ? `Delete ${productName(target.line) || 'this line'} from bill ${ref}?` : `Delete bill ${ref}?`;
  const what = oneLine ? `This line of ${money(f.total, cur)}` : `The ${money(f.total, cur)} bill`;
  const stock = f.products > 0 ? ` Its ${fmtQty(f.pieces)} ${f.pieces === 1 ? 'piece comes' : 'pieces come'} back out of stock` : '';
  const cash = f.cashBack > 0.005 ? `${stock ? ', and the' : ' The'} ${money(f.cashBack, cur)} paid with it is put back in your accounts.` : (stock ? '.' : '');
  const owes = f.owedDrop > 0.005 ? ` You owe ${supplier} ${money(f.owedDrop, cur)} less.` : '';
  const date = fmtDate(b.date, { year: false });

  if (f.reason) {
    return (
      <Dialog open onClose={onClose} width={460} label={title}
        header={(
          <div className="flex items-center gap-3">
            <span className="grid h-9 w-9 flex-none place-items-center rounded-full bg-tile text-mute"><Clock size={17} /></span>
            <h3 className="min-w-0 break-words font-tight text-[18px] font-semibold tracking-[-0.01em]">{oneLine ? 'This line cannot be deleted yet' : `Bill ${ref} cannot be deleted yet`}</h3>
          </div>
        )}
        footer={<Button variant="secondary" onClick={onClose}>Close</Button>}>
        <p className="text-[13.5px] leading-normal text-ink-2" data-testid="delete-purchase-held">{f.reason}</p>
      </Dialog>
    );
  }

  return (
    <Dialog open onClose={busy ? () => {} : onClose} width={460} label={title}
      header={(
        <div className="flex items-center gap-3">
          <span className="grid h-9 w-9 flex-none place-items-center rounded-full bg-bad-soft text-bad-text"><Trash2 size={17} /></span>
          <div className="min-w-0">
            <h3 className="break-words font-tight text-[18px] font-semibold tracking-[-0.01em]">{title}</h3>
            <p className="mt-0.5 text-[12.5px] text-body">{[f.credit ? 'Credit bill' : 'Paid bill', date, supplier].filter(Boolean).join(' · ')}</p>
          </div>
        </div>
      )}
      footer={(
        <>
          <Button variant="secondary" onClick={onClose} disabled={busy}>Keep it</Button>
          <Button variant="destructive" onClick={onConfirm} disabled={busy || unconfirmed}>{busy ? 'Deleting…' : oneLine ? 'Delete line' : 'Delete bill'}</Button>
        </>
      )}>
      <p className="text-[13.5px] leading-normal text-ink-2" data-testid="delete-purchase-text">
        {what} is removed from Purchases and from {supplier}&apos;s ledger.{stock}{cash}{owes}
      </p>
      <dl className="mt-3.5 overflow-hidden rounded-xl border border-line">
        <Detail label={oneLine ? 'Line' : 'Bill'}>{[money(f.total, cur), f.credit ? 'Credit' : 'Paid', date].filter(Boolean).join(' · ')}</Detail>
        {f.products > 0 && <Detail label="Stock out">{f.products} {f.products === 1 ? 'product' : 'products'}, {fmtQty(f.pieces)} {f.pieces === 1 ? 'piece' : 'pieces'}</Detail>}
        {f.after !== null && (
          <Detail label={`You owe ${supplier} after`} sub={f.owedDrop > 0.005 ? `now ${money(f.before, cur)}` : 'no change'}>
            {money(f.after, cur)}
          </Detail>
        )}
        {f.cashBack > 0.005
          ? <Detail label="Cash book" sub="entry removed">+ {money(f.cashBack, cur)}</Detail>
          : <Detail label="Cash book" sub="nothing was paid with it">No change</Detail>}
      </dl>
      <span className="mt-3 block text-[12px] text-mute">This cannot be undone. To bring it back, enter the bill again.</span>
      {refused && (
        <div role="alert" className="mt-3 rounded-[10px] bg-bad-soft px-3 py-2.5 text-[12.5px] text-bad-text">
          <b className="block font-tight font-semibold">Not deleted</b>
          <span className="block break-words">{classifyWrite(failure, { noun: 'delete' }).detail}</span>
        </div>
      )}
      {unconfirmed && <WriteFailure error={failure} noun="delete" className="mt-3" onReread={onReread} />}
    </Dialog>
  );
}

const fmtQty = (n) => (Number.isInteger(n) ? String(n) : Number(n).toLocaleString('en-IN', { maximumFractionDigits: 3 }));

const Detail = ({ label, sub, children }) => (
  <div className="flex justify-between gap-3 border-t border-sep px-3.5 py-2.5 text-[13px] first:border-t-0">
    <dt className="min-w-0 text-body">{label}</dt>
    <dd className="m-0 text-right font-tight font-semibold text-ink tabular-nums">
      {children}
      {sub && <small className="block font-sans text-[12px] font-medium text-mute">{sub}</small>}
    </dd>
  </div>
);
