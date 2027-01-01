import React from 'react';
import { CornerDownRight, Loader2, RefreshCw, Trash2 } from 'lucide-react';
import { Button } from '../ui/button';
import { cn, formatShortDateTime } from '../../lib/utils';
import { amountOf, canBeAsked, isRefused, saidNo } from '../../lib/discardRefused';
import { adviceOf, count, reasonOf, titleOf, withIt } from './queueWords';

/** What the entry carries, for support. */
const Payload = ({ ops }) => (
  <details className="mt-3">
    <summary className="cursor-pointer text-[12px] text-mute hover:text-ink">payload</summary>
    <pre className="mt-2 overflow-x-auto rounded-lg bg-tile px-3 py-2 text-[11px] tabular-nums text-body">
      {JSON.stringify(ops.length > 1 ? ops.map((o) => ({ [o.table]: o.payload })) : ops[0].payload, null, 2)}
    </pre>
  </details>
);

/** One entry of the queue; a bill with what waits behind it. `off`: no internet, or something is being sent. */
export default function QueueCard({ card, about, cash, off, sending, otherShop = false, onDiscard, onRetry }) {
  const { op, kind, payments, changes, shared } = card;
  const failed = op.status === 'FAILED';
  const refused = isRefused(op);
  const amount = kind === 'change' ? 0 : amountOf(op);
  const reason = reasonOf(op);
  const n = payments.length + changes.length;
  const label = otherShop ? 'Other shop' : refused ? 'Refused' : failed ? 'Not sent' : 'Waiting to send';
  return (
    <section aria-label={titleOf(op, about)} className="mb-3 rounded-[14px] border border-line bg-surface p-4">
      <div className="flex items-start justify-between gap-3">
        <div className="min-w-0">
          <div className="flex flex-wrap items-center gap-x-2 gap-y-1">
            <h2 className="min-w-0 break-words font-tight text-[16px] font-semibold text-ink">{titleOf(op, about)}</h2>
            <span className={cn('shrink-0 rounded-pill px-2.5 py-0.5 text-[12px] font-medium', failed && !otherShop ? 'bg-bad-soft text-bad-text' : 'bg-amber-soft text-amber-text')}>{label}</span>
          </div>
          <p className="mt-1 text-[13px] text-body">
            {[about.customer, formatShortDateTime(op.createdAt), op.attempts > 0 && `tried ${count(op.attempts, 'time')}`].filter(Boolean).join(' · ')}
          </p>
        </div>
        {amount > 0 && <b className="shrink-0 font-tight text-[16px] font-semibold tabular-nums text-ink">{cash(amount)}</b>}
      </div>

      {op.lastError && (
        <div className="mt-3 break-words rounded-[10px] bg-bad-soft px-3.5 py-3 text-[13.5px] leading-[1.45] text-ink">
          <b className="block font-medium text-bad-text">
            {refused ? 'Refused by the server · not in the books' : failed ? 'Not sent' : `${saidNo(op) ? 'Refused by the server' : 'The last try did not go'} · it is tried again`}
          </b>
          {reason.title && <b className="font-semibold">{reason.title}. </b>}{reason.text}
          {op.lastCode && <small className="mt-1 block text-[12px] text-body">SYNC-03 · {op.lastCode}</small>}
        </div>
      )}
      {n > 0 && (
        <p className="mt-3 flex gap-2 text-[13px] text-ink-2">
          <CornerDownRight size={15} className="mt-0.5 shrink-0 text-mute" aria-hidden="true" />
          <span>Goes with this {kind}: {withIt(payments.map((p) => ({ amount: amountOf(p) })), changes.length, cash)}, {n === 1 ? '' : n === 2 ? 'both ' : 'all '}waiting.</span>
        </p>
      )}
      {shared.length > 0 && <p className="mt-2 text-[13px] text-body">{count(shared.length, 'payment')} for this and other bills {shared.length === 1 ? 'is' : 'are'} listed apart.</p>}
      {!otherShop && <p className="mt-3 text-[13px] text-body">{failed ? adviceOf(op) : 'It sends by itself. A waiting entry cannot be discarded.'}</p>}
      <Payload ops={[op, ...payments, ...changes]} />
      {failed && !otherShop && (
        <div className="mt-4 flex justify-end gap-2 max-sm:[&>*]:flex-1">
          {refused && canBeAsked(op) && (
            <Button variant="outline" className="text-bad-text" disabled={off} onClick={() => onDiscard(card)}><Trash2 /> Discard</Button>
          )}
          <Button variant="dark" disabled={off} onClick={() => onRetry(card)}>
            {sending ? <Loader2 className="animate-spin" /> : <RefreshCw />} Retry
          </Button>
        </div>
      )}
    </section>
  );
}
