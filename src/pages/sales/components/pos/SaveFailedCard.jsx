import React, { useState } from 'react';
import { AlertTriangle, ChevronDown, CloudOff } from 'lucide-react';
import { Button } from '../../../../components/ui/button';
import { cn } from '../../../../lib/utils';
import { useReverseCollection } from '../../../../components/sales/reverseCollectionContext';
import { collectedRefusal, collectedSentence, rupees } from '../../../../lib/reverseCollection';

/**
 * The app's error card (lib/errorCodes.js) in place of the money panel when a
 * save did not go through: the outcome as the headline (true, and never "Not
 * saved" for a dropped connection), the support code, one sentence, two
 * actions, and the reference under Details. Everything typed stays as it was.
 */
export default function SaveFailedCard({ failure, reference, onCheckHistory, onRetry, onBack, retrying }) {
  const [open, setOpen] = useState(false);
  const rev = useReverseCollection();
  if (!failure) return null;
  // "Money already collected" (edit refused): the card says it with the shop's
  // own money format, and a login that may reverse gets the button that does it.
  const coll = failure.refusal === 'Money already collected' ? collectedRefusal(failure.raw) : null;
  const collSentence = coll ? collectedSentence(coll, { cur: rev.cur, canReverse: rev.canReverse && !!rev.editSaleId }) : null;
  const reversedHere = coll && rev.lastReversed && rev.lastReversed.saleId === rev.editSaleId ? rev.lastReversed : null;
  const Icon = failure.code === 'NET-01' ? CloudOff : AlertTriangle;
  return (
    <div role="alert" className="rounded-2xl border border-line bg-tile px-[18px] py-4 flex flex-col gap-2.5" data-testid="pos-save-failed">
      <div className="flex items-center gap-2.5">
        <Icon size={20} className="text-ink-2 shrink-0" />
        <b className="flex-1 font-tight text-[17px] font-semibold text-ink" data-testid="pos-save-failed-headline">{failure.headline}</b>
        <span className="font-tight text-[12px] font-bold bg-surface border border-line rounded-lg px-2 py-0.5" data-testid="pos-save-failed-code">{failure.code}</span>
      </div>
      <p className="text-[14px] text-ink-2 leading-[1.5]" data-testid="pos-save-failed-sentence">{collSentence || failure.sentence}</p>
      {reversedHere && (
        <p role="status" data-testid="pos-save-reversed" className="text-[13px] font-medium text-out">
          {rupees(reversedHere.amount, rev.cur)} was reversed. Press Try again to save your edit.
        </p>
      )}
      {coll && coll.reverse != null && rev.canReverse && rev.editSaleId && !reversedHere && (
        <Button variant="dark" className="!h-11 !rounded-xl" data-testid="pos-reverse-now"
          onClick={() => rev.open({ saleId: rev.editSaleId, amount: coll.reverse, why: `to allow the edit to ${rupees(coll.total, rev.cur)}` })}>
          Reverse {rupees(coll.reverse, rev.cur)} now
        </Button>
      )}
      <div className="flex gap-2">
        {failure.mayHaveSaved ? (
          <Button variant="secondary" className="flex-1 !h-11 !rounded-xl bg-surface" onClick={onCheckHistory}>Check Sales history</Button>
        ) : (
          <Button variant="secondary" className="flex-1 !h-11 !rounded-xl bg-surface" onClick={onBack}>Back to bill</Button>
        )}
        <Button variant="dark" className="flex-1 !h-11 !rounded-xl" onClick={onRetry} disabled={retrying}>{retrying ? 'Trying again' : 'Try again'}</Button>
      </div>
      <div className="border-t border-line pt-2.5 text-[12.5px] text-body">
        <button type="button" onClick={() => setOpen((o) => !o)} aria-expanded={open} className="w-full flex items-center justify-between">
          <span className="inline-flex items-center gap-1">Details <ChevronDown size={13} className={cn('transition-transform', open && 'rotate-180')} /></span>
          <span className="tabular-nums">Reference <b className="font-tight font-semibold text-ink tracking-[0.04em]" data-testid="pos-save-failed-ref">{reference}</b></span>
        </button>
        {open && (
          <div className="mt-2 space-y-1">
            <div><b className="font-semibold text-ink">{failure.code}</b> · {failure.title}</div>
            <div>{failure.advice}</div>
            <div className="text-mute">Give support the reference so they can find this.</div>
          </div>
        )}
      </div>
      <p className="text-[12px] text-mute">
        The bill, the client and the payment are all kept as typed.
        {failure.mayHaveSaved ? ' Try again sends the same bill, so it cannot be saved twice.' : ''}
      </p>
    </div>
  );
}
