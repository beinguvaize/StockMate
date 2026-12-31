import React, { useEffect, useRef, useState } from 'react';
import { Trash2 } from 'lucide-react';
import Dialog from '../ui/Dialog';
import { Button } from '../ui/button';
import WriteFailure from '../invoices/WriteFailure';
import { formatDate } from '../../lib/utils';
import { money } from '../../lib/clientView';
import { mayHaveSaved, methodWord, owesAfter, runPaymentWrite } from './paymentActions';

/**
 * Delete this payment? (approved mockup clients-21). The one place a client
 * payment is deleted from the account page: the row menu and Edit payment
 * both open it. Deleting is today's delete_client_payment through usePeople,
 * unchanged. On failure the dialog stays open with the real reason.
 */
export default function DeletePaymentDialog({ target, clientName, cur = '₹', balance = null, deleteClientPayment, onDone, onClose, onReread }) {
  const open = !!target;
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState(null);
  const inFlight = useRef(false);
  useEffect(() => {
    if (!open) return;
    setBusy(false); setFailure(null); inFlight.current = false;
  }, [open, target?.id]); // eslint-disable-line react-hooks/exhaustive-deps
  if (!open) return null;

  const confirm = () => runPaymentWrite(() => deleteClientPayment(target.id), {
    guard: inFlight, noun: 'delete',
    onStart: () => { setBusy(true); setFailure(null); },
    onFail: setFailure,
    onDone: (res) => onDone?.('delete', res),
    onSettle: () => setBusy(false),
  });

  return (
    <DeletePaymentView target={target} clientName={clientName} cur={cur} balance={balance}
      busy={busy} failure={failure} onConfirm={confirm} onClose={onClose}
      onReread={onReread ? async () => { await onReread(); onClose(); } : undefined} />
  );
}

/** The dialog itself, all state passed in (so its wiring can be tested without a browser). */
export function DeletePaymentView({ target, clientName, cur, balance, busy, failure, onConfirm, onClose, onReread }) {
  const unconfirmed = mayHaveSaved(failure);
  const isCash = String(target.method || '').toUpperCase() === 'CASH';
  const word = methodWord(target.method);
  const after = owesAfter(balance, target.amount, 0);
  const from = clientName ? ` from ${clientName}` : '';
  return (
    <Dialog open onClose={busy ? () => {} : onClose} width={460} label="Delete this payment?"
      header={(
        <div className="flex items-center gap-3">
          <span className="grid h-9 w-9 flex-none place-items-center rounded-full bg-bad-soft text-bad-text"><Trash2 size={17} /></span>
          <h3 className="font-tight text-[18px] font-semibold tracking-[-0.01em]">Delete this payment?</h3>
        </div>
      )}
      footer={(
        <>
          <Button variant="secondary" onClick={onClose} disabled={busy}>Keep it</Button>
          <Button variant="destructive" onClick={onConfirm} disabled={busy || unconfirmed}>{busy ? 'Deleting' : 'Delete payment'}</Button>
        </>
      )}>
      <p className="text-[13.5px] leading-normal text-ink-2">
        The {money(target.amount, cur)}{word ? ` ${word}` : ''} payment{from} is removed. Their bills and balance are worked out again
        from the payments left, and the entry in your {isCash ? 'cash book' : 'accounts'} is removed too.
      </p>
      <dl className="mt-3.5 overflow-hidden rounded-xl border border-line">
        <Detail label="Payment">{[money(target.amount, cur), target.methodLabel, formatDate(target.date)].filter(Boolean).join(' · ')}</Detail>
        {after !== null && (
          <Detail label={`${clientName || 'The client'} owes after`} sub={`now ${money(balance, cur)}`}>{money(after, cur)}</Detail>
        )}
        {isCash && <Detail label="Cash book" sub="entry removed">− {money(target.amount, cur)}</Detail>}
      </dl>
      <span className="mt-3 block text-[12px] text-mute">To bring it back, record the payment again.</span>
      <WriteFailure error={failure} noun="delete" className="mt-3" onReread={onReread} />
    </Dialog>
  );
}

const Detail = ({ label, sub, children }) => (
  <div className="flex justify-between gap-3 border-t border-sep px-3.5 py-2.5 text-[13px] first:border-t-0">
    <dt className="min-w-0 text-body">{label}</dt>
    <dd className="m-0 text-right font-tight font-semibold text-ink tabular-nums">
      {children}
      {sub && <small className="block font-sans text-[12px] font-medium text-mute">{sub}</small>}
    </dd>
  </div>
);
