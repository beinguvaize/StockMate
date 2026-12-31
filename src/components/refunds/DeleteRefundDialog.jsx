import React, { useEffect, useRef, useState } from 'react';
import { Trash2, Banknote, ArrowDownLeft, Info } from 'lucide-react';
import Dialog from '../ui/Dialog';
import { Button } from '../ui/button';
import WriteFailure from '../invoices/WriteFailure';
import { formatDate, formatTime } from '../../lib/utils';
import { refundTitle, deleteRefundLines } from '../../lib/clientRefund';
import { mayHaveSaved, runPaymentWrite } from '../clients/paymentActions';

/**
 * Delete this refund? (cash-refund mockup Web 4). Owner only: the caller
 * shows it to the owner only, and delete_client_refund refuses anyone else
 * (REFUND_DELETE_OWNER_ONLY, shown in its own words). A plain red button, as
 * Delete payment. On failure the dialog stays open with the server's reason;
 * a dropped connection says it may have gone through and offers a re-read.
 *
 *   refund        client_refunds row
 *   deleteRefund  (refundId) => { success } | { error }
 */
export default function DeleteRefundDialog({ refund, clientName = '', cur = '₹', deleteRefund, onDone, onClose, onReread }) {
  const open = !!refund;
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState(null);
  const inFlight = useRef(false);
  useEffect(() => {
    if (!open) return;
    setBusy(false); setFailure(null); inFlight.current = false;
  }, [open, refund?.id]);
  if (!open) return null;

  const confirm = () => runPaymentWrite(() => deleteRefund(refund.id), {
    guard: inFlight, noun: 'delete',
    onStart: () => { setBusy(true); setFailure(null); },
    onFail: setFailure,
    onDone: (res) => onDone?.(refund, res),
    onSettle: () => setBusy(false),
  });

  return (
    <DeleteRefundView refund={refund} clientName={clientName} cur={cur} busy={busy} failure={failure}
      onConfirm={confirm} onClose={onClose}
      onReread={onReread ? async () => { await onReread(); onClose(); } : undefined} />
  );
}

const ICON = { book: Banknote, credit: ArrowDownLeft, rule: Info };

/** The dialog itself, all state passed in. */
export function DeleteRefundView({ refund, clientName, cur, busy, failure, onConfirm, onClose, onReread }) {
  const unconfirmed = mayHaveSaved(failure);
  const when = [formatDate(refund.date), refund.created_at ? formatTime(refund.created_at) : ''].filter(Boolean).join(', ');
  const lines = deleteRefundLines(refund, clientName, cur, formatDate);
  return (
    <Dialog open onClose={busy ? () => {} : onClose} width={480} label="Delete this refund?"
      header={(
        <div className="flex items-start gap-3">
          <span className="grid h-10 w-10 flex-none place-items-center rounded-full bg-bad-soft text-bad-text"><Trash2 size={19} /></span>
          <div className="min-w-0">
            <h3 className="font-tight text-[18px] font-semibold tracking-[-0.01em]">Delete this refund?</h3>
            <p className="mt-0.5 text-[13px] text-body">{refundTitle(refund, cur)}{when ? `, ${when}` : ''}</p>
          </div>
        </div>
      )}
      footer={(
        <>
          <Button variant="secondary" onClick={onClose} disabled={busy}>Cancel</Button>
          <Button variant="destructive" onClick={onConfirm} disabled={busy || unconfirmed}>{busy ? 'Deleting' : 'Delete refund'}</Button>
        </>
      )}>
      <ul className="m-0 list-none p-0">
        {lines.map((l) => {
          const Icon = ICON[l.key];
          return (
            <li key={l.key} className="flex gap-2.5 border-t border-sep py-2.5 text-[13.5px] leading-snug text-ink-2 first:border-t-0">
              <Icon size={17} className={l.key === 'credit' ? 'mt-px shrink-0 text-good-text' : l.key === 'rule' ? 'mt-px shrink-0 text-mute' : 'mt-px shrink-0 text-ink-2'} />
              <span className="min-w-0">{l.text}</span>
            </li>
          );
        })}
      </ul>
      <span className="mt-1 block text-[12px] text-mute">Only the owner sees this.</span>
      <WriteFailure error={failure} noun="delete" className="mt-3" onReread={onReread} />
    </Dialog>
  );
}
