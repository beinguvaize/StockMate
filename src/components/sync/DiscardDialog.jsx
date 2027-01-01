import React from 'react';
import { CheckCircle2, Loader2 } from 'lucide-react';
import Dialog from '../ui/Dialog';
import { Button } from '../ui/button';
import { formatShortDateTime } from '../../lib/utils';
import { amountOf, changeOf } from '../../lib/discardRefused';
import { count, plainWords, titleOf, withIt } from './queueWords';

const Row = ({ label, value }) => (
  <div className="flex justify-between gap-3 border-t border-sep py-2.5 text-[14px] text-ink first:border-t-0">
    <span>{label}</span><b className="font-tight font-semibold tabular-nums">{value}</b>
  </div>
);

/** The server has it: nothing was discarded. */
function Saved({ title, subtitle, thing, isBill, result, cash, onKeep, onOpenBill }) {
  const { row, payments, changes } = result;
  const gone = row.deleted_at ? 'It was deleted since' : row.voided_at ? 'It was cancelled since' : null;
  const stays = withIt(payments, 0, cash, '');
  const rest = [stays && `Its ${stays}`, changes > 0 && `${stays ? 'its' : 'Its'} ${changes === 1 ? 'change' : count(changes, 'change')}`].filter(Boolean).join(' and ');
  return (
    <Dialog open onClose={onKeep} width={480} title="Nothing was discarded" subtitle={subtitle}
      footer={(
        <>
          {isBill && !row.deleted_at && <Button variant="secondary" onClick={onOpenBill}>Open the bill</Button>}
          <Button variant="dark" onClick={onKeep}>OK</Button>
        </>
      )}>
      <div className="flex gap-3 rounded-xl bg-good-soft px-3.5 py-3 text-[14px] leading-[1.45] text-ink">
        <CheckCircle2 size={18} className="mt-0.5 shrink-0 text-good-text" aria-hidden="true" />
        <div>
          <b className="block font-semibold">{title} is already saved</b>
          The server has it{(row.totalAmount ?? row.amount) != null && `, for ${cash(row.totalAmount ?? row.amount)}`}. {gone ? `${gone}.` : thing === 'product' ? 'It is in your list.' : 'It is in your books.'}
        </div>
      </div>
      <p className="mt-3.5 text-[14px] font-semibold text-ink">{gone ? `Look at it before you enter the ${thing} again.` : 'Do not enter it again.'}</p>
      <p className="mt-1.5 text-[13.5px] text-ink-2">It leaves this list.{rest && ` ${rest} ${payments.length + changes > 1 ? 'stay' : 'stays'} and will be sent.`}</p>
    </Dialog>
  );
}

/**
 * Asked before a refused entry is discarded, and what came of it when nothing was (lib/discardRefused).
 * `result`: null while asking; 'saved' the server has it; 'kept' nothing was changed; 'unsure' look again.
 */
export default function DiscardDialog({ card, about, cash, busy, online, result, onKeep, onDiscard, onOpenBill }) {
  const { op, payments, changes, shared } = card;
  const isBill = card.kind === 'bill';
  const thing = card.kind;
  const of = card.kind === 'change' ? changeOf(op)?.kind : null;
  const title = titleOf(op, about);
  const subtitle = [about.customer, formatShortDateTime(op.createdAt)].filter(Boolean).join(' · ');

  if (result?.kind === 'saved') return <Saved {...{ title, subtitle, thing, isBill, result, cash, onKeep, onOpenBill }} />;
  if (result) {
    return (
      <Dialog open onClose={onKeep} width={480} title={result.kind === 'unsure' ? 'Look at the list again' : 'Nothing was discarded'} subtitle={subtitle}
        footer={<Button variant="dark" onClick={onKeep}>OK</Button>}>
        <p role="alert" className="break-words text-[14px] leading-[1.5] text-ink">Why: {plainWords(result.why)}.</p>
        {result.kind === 'kept' && <p className="mt-2 text-[13.5px] text-body">{title} is discarded only when the server says that it does not have it.</p>}
      </Dialog>
    );
  }
  return (
    <Dialog open onClose={busy ? () => {} : onKeep} width={480} title={`Discard ${title[0].toLowerCase()}${title.slice(1)}?`} subtitle={subtitle}
      footer={(
        <>
          <Button variant="secondary" disabled={busy} onClick={onKeep}>Keep it</Button>
          <Button variant="destructive" disabled={busy || !online} onClick={onDiscard}>{busy && <Loader2 className="animate-spin" />}{busy ? 'Checking…' : 'Discard'}</Button>
        </>
      )}>
      <div className="rounded-xl bg-tile px-3.5 py-1 empty:hidden">
        {amountOf(op) > 0 && <Row label={`The ${thing}`} value={cash(amountOf(op))} />}
        {payments.map((p) => <Row key={p.opId} label="Its payment, waiting" value={cash(amountOf(p))} />)}
        {changes.length > 0 && <Row label={`Its ${changes.length === 1 ? 'change' : 'changes'}, waiting`} value={changes.length} />}
      </div>
      <p className="mt-3.5 text-[14px] leading-[1.5] text-ink">
        {isBill ? "This sale is not in your books. If you discard it, it will not be recorded: no stock moves and the customer's account is not changed."
          : of ? `If you discard it, this change is not made.`
          : `This ${thing} is not in your ${thing === 'product' ? 'list' : 'books'}. If you discard it, it will not be recorded${thing === 'payment' ? ": the customer's account is not changed" : ''}.`}
      </p>
      {shared.length > 0 && <p className="mt-2 text-[13.5px] text-ink-2">{count(shared.length, 'payment')} for this and other bills {shared.length === 1 ? 'stays' : 'stay'} in the list.</p>}
      <p className="mt-2.5 text-[14px] font-semibold text-ink">{!of && `If the ${isBill ? 'sale' : thing} was real, enter it again. `}This cannot be undone.</p>
      <p className="mt-2.5 text-[13px] text-body">We check with the server first. If it {of ? 'has' : 'already has'} the {of || thing}, nothing is discarded.</p>
    </Dialog>
  );
}
