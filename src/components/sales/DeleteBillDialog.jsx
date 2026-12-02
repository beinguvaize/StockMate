import React, { useEffect, useRef, useState } from 'react';
import { Trash2 } from 'lucide-react';
import Dialog from '../ui/Dialog';
import { Button } from '../ui/button';
import WriteFailure from '../invoices/WriteFailure';
import { formatDate } from '../../lib/utils';
import { money } from '../../lib/clientView';
import { METHOD_LABEL } from '../../lib/clientStatement';
import { classifyWriteFailure } from '../../lib/writeOutcome';
import { billDeleteEffect, billRef } from '../../lib/billDelete';
import { runPaymentWrite } from '../clients/paymentActions';

/**
 * Delete bill <ref>? (Client Account mockup, boards W3 and W3b). The one
 * place a bill is deleted from, on the Client Account and the Sales page.
 * Deleting is delete_sale (stock back, the bill and its automatic invoice
 * hidden; the server refuses a bill with a return, a GST invoice or an IRN,
 * and says why). A plain red button after the explaining dialog (owner's
 * choice), no hold. On failure the dialog stays open with the server's
 * reason; an unclear result says it may have gone through, never "Not saved".
 *
 *   sale        the sales row (items, totalAmount, paidAmount, paymentMethod)
 *   clientName  the bill's client, or '' for a walk-in
 *   balance     the client's balance when known (display only)
 *   store       where void_sale puts the stock back, when known
 *   deleteSale  (id) => { error } | { success }
 */
export default function DeleteBillDialog({ sale, clientName = '', cur = '₹', balance = null, store = '', deleteSale, onDone, onClose, onReread }) {
  const open = !!sale;
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState(null);
  const inFlight = useRef(false);
  useEffect(() => {
    if (!open) return;
    setBusy(false); setFailure(null); inFlight.current = false;
  }, [open, sale?.id]);
  if (!open) return null;

  const confirm = () => runPaymentWrite(() => deleteSale(sale.id), {
    guard: inFlight, noun: 'delete',
    onStart: () => { setBusy(true); setFailure(null); },
    onFail: setFailure,
    onDone: (res) => onDone?.(sale, res),
    onSettle: () => setBusy(false),
  });

  return (
    <DeleteBillView sale={sale} clientName={clientName} cur={cur} balance={balance} store={store}
      busy={busy} failure={failure} onConfirm={confirm} onClose={onClose}
      onReread={onReread ? async () => { await onReread(); onClose(); } : undefined} />
  );
}

const methodName = (m) => METHOD_LABEL[m] || (m ? m.charAt(0) + m.slice(1).toLowerCase() : 'Cash');

/** The dialog itself, all state passed in (so its wiring can be tested without a browser). */
export function DeleteBillView({ sale, clientName, cur, balance, store, busy, failure, onConfirm, onClose, onReread }) {
  const e = billDeleteEffect(sale, clientName ? balance : null);
  const unconfirmed = !!failure && classifyWriteFailure(failure).maySaved;
  const refused = !!failure && !unconfirmed;
  const ref = billRef(sale.id);
  const date = formatDate(String(sale.date || sale.created_at || '').slice(0, 10));
  const how = e.credit ? 'Credit bill' : `Paid by ${methodName(e.method)} at the counter`;
  const whose = clientName ? `${clientName}'s account and from Sales` : 'Sales';
  const goods = e.products > 0
    ? ` Its ${e.products} ${e.products === 1 ? 'product goes' : 'products go'} back into stock`
    : '';
  const money_ = e.own > 0
    ? `${goods ? ', and the' : ' The'} ${money(e.own, cur)} ${methodName(e.method)} received with it is taken out of your accounts.`
    : (goods ? '.' : '');
  const receipts = e.credit && clientName
    ? ` Payments ${clientName} made stay on their account and go to their other bills, oldest first.`
    : '';
  const bookLabel = e.method === 'CASH' ? 'Cash book' : `${methodName(e.method)} entry`;

  return (
    <Dialog open onClose={busy ? () => {} : onClose} width={460} label={`Delete bill ${ref}?`}
      header={(
        <div className="flex items-center gap-3">
          <span className="grid h-9 w-9 flex-none place-items-center rounded-full bg-bad-soft text-bad-text"><Trash2 size={17} /></span>
          <div className="min-w-0">
            <h3 className="font-tight text-[18px] font-semibold tracking-[-0.01em]">Delete bill {ref}?</h3>
            <p className="mt-0.5 text-[12.5px] text-body">{[how, date, clientName].filter(Boolean).join(' · ')}</p>
          </div>
        </div>
      )}
      footer={(
        <>
          <Button variant="secondary" onClick={onClose} disabled={busy}>Keep it</Button>
          <Button variant="destructive" onClick={onConfirm} disabled={busy || unconfirmed}>{busy ? 'Deleting…' : 'Delete bill'}</Button>
        </>
      )}>
      <p className="text-[13.5px] leading-normal text-ink-2" data-testid="delete-bill-text">
        The {money(e.total, cur)} bill is removed from {whose}.{goods}{money_}{receipts}
      </p>
      <dl className="mt-3.5 overflow-hidden rounded-xl border border-line">
        <Detail label="Bill">{[money(e.total, cur), e.credit ? 'Credit' : methodName(e.method), date].filter(Boolean).join(' · ')}</Detail>
        {e.products > 0 && (
          <Detail label="Stock back" sub={store ? `to ${store}` : null}>
            {e.products} {e.products === 1 ? 'product' : 'products'}, {fmtQty(e.pieces)} {e.pieces === 1 ? 'piece' : 'pieces'}
          </Detail>
        )}
        {e.after !== null && (
          <Detail label={`${clientName} owes after`} sub={e.drop > 0.005 ? `now ${money(e.before, cur)}` : 'no change, the bill was paid'}>
            {e.after < 0 ? `${money(-e.after, cur)} advance` : money(e.after, cur)}
          </Detail>
        )}
        {e.own > 0
          ? <Detail label={bookLabel} sub="entry removed">− {money(e.own, cur)}</Detail>
          : <Detail label="Cash book" sub="nothing was paid at the counter">No change</Detail>}
      </dl>
      <span className="mt-3 block text-[12px] text-mute">This cannot be undone. To bring it back, make the bill again.</span>
      {refused && (
        <div role="alert" className="mt-3 rounded-[10px] bg-bad-soft px-3 py-2.5 text-[12.5px] text-bad-text">
          <b className="block font-tight font-semibold">Not deleted</b>
          <span className="block break-words">{classifyWriteFailure(failure, { noun: 'delete' }).detail}</span>
        </div>
      )}
      {unconfirmed && <WriteFailure error={failure} noun="delete" className="mt-3" onReread={onReread} />}
    </Dialog>
  );
}

const fmtQty = (n) => (Number.isInteger(n) ? String(n) : Number(n).toLocaleString('en-IN', { maximumFractionDigits: 3 }));

const Detail = ({ label, sub, children }) => (
  <div className="flex justify-between gap-3 border-t border-sep px-3.5 py-2.5 text-[13px] first:border-t-0">
    <dt className="text-body">{label}</dt>
    <dd className="m-0 text-right font-tight font-semibold text-ink tabular-nums">
      {children}
      {sub && <small className="block font-sans text-[12px] font-medium text-mute">{sub}</small>}
    </dd>
  </div>
);
