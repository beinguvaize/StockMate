import React from 'react';
import { formatCurrency, cn } from '../../../../lib/utils';
import { clientAccountView, accountNoteText } from '../../../../lib/balanceState';
import { initialsOf } from '../../../../lib/clientView';

/**
 * "Client account" on the payment step (approved mockup client-balance 5):
 * reads like a ledger, owes now, + this bill, - paying now, = after, and
 * follows the amount received as it is typed. Display only: every figure
 * comes in already worked out by the till (owes = the client's balance,
 * paying = resolvePaid's paid, after = owedAfterBill). Any named client;
 * the caller shows nothing for a walk-in.
 */
const FIG = { owes: 'text-bad-text', advance: 'text-good-text', settled: 'text-mute' };
const FOOT = {
  owes: 'bg-bad-soft text-bad-text', advance: 'bg-good-soft text-good-text', settled: 'bg-tile text-body',
};

export default function ClientAccount({ name, owes, bill, paying, after, noteBase, withoutThisBill = false, fmt = formatCurrency, className }) {
  const v = clientAccountView({ owes, bill, paying, after, noteBase: noteBase ?? owes, withoutThisBill });
  const note = accountNoteText(v.after.note, fmt);
  return (
    <div data-testid="pos-client-account" data-after={v.after.state} aria-live="polite"
      className={cn('mt-3 overflow-hidden rounded-2xl bg-surface shadow-[inset_0_0_0_1px_var(--color-line)]', className)}>
      <div className="flex items-center gap-2.5 border-b border-sep px-3.5 py-2.5">
        <span className="grid h-7 w-7 shrink-0 place-items-center rounded-full bg-amber-soft font-tight text-[11px] font-semibold text-amber-text">
          {initialsOf(name || '')}
        </span>
        <b className="min-w-0 flex-1 truncate font-tight text-[13px] font-semibold text-ink">Client account · {name}</b>
      </div>
      <dl className="px-3.5 py-2 text-[13px] tabular-nums">
        <div className="flex items-center justify-between py-1">
          <dt className={FIG[v.now.state]}>{v.now.label}</dt>
          <dd className={cn('font-tight font-semibold', FIG[v.now.state])} data-testid="ca-now">{fmt(v.now.abs)}</dd>
        </div>
        <div className="flex items-center justify-between py-1">
          <dt className="text-body">This bill</dt>
          <dd className="font-tight font-semibold text-ink" data-testid="ca-bill">+ {fmt(v.bill)}</dd>
        </div>
        <div className="flex items-center justify-between py-1">
          <dt className="text-body">Paying now</dt>
          <dd className="font-tight font-semibold text-ink" data-testid="ca-paying">− {fmt(v.paying)}</dd>
        </div>
      </dl>
      <div className={cn('flex items-center justify-between gap-3 px-3.5 py-3', FOOT[v.after.tone])} data-testid="ca-after-row">
        <span className="min-w-0">
          <span className="block font-tight text-[11px] font-semibold uppercase tracking-[0.07em]">{v.after.label}</span>
          <span className="block text-[11.5px] leading-tight opacity-90" data-testid="ca-note">{note}</span>
        </span>
        <b className="font-tight text-[24px] font-semibold leading-none tracking-[-0.02em] tabular-nums" data-testid="pos-owed-after">
          {v.after.state === 'settled' ? 'Settled' : fmt(v.after.abs)}
        </b>
      </div>
    </div>
  );
}
