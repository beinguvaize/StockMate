import React from 'react';
import { cn } from '../../lib/utils';
import { money } from '../../lib/clientView';
import { formatCurrency } from '../../lib/utils';
import { balanceState } from '../../lib/balanceState';

/**
 * One way to show what a client owes (approved mockups client-balance 1-4).
 * Always a positive figure with one of three words under it: Owes you
 * (red), Advance (green), Settled (grey). Display only: `amount` is the
 * books' signed balance, passed through unchanged.
 *
 * size: row (16px) | strip (19px) | header (32px).
 * settledAs="pill" shows a quiet "Settled" pill instead of a zero figure.
 */
const TONE = {
  owes: { fig: 'text-bad-text', box: 'bg-bad-soft' },
  advance: { fig: 'text-good-text', box: 'bg-good-soft' },
  settled: { fig: 'text-mute', box: 'bg-tile' },
};
const SIZE = { row: 'text-[16px]', strip: 'text-[19px]', header: 'text-[32px] tracking-[-0.02em]' };

export const balanceLabel = (amount, cur = '₹') => {
  const { state, abs, word } = balanceState(amount);
  if (state === 'settled') return word;
  const unit = cur === '₹' ? 'rupees' : cur;
  return `${word} ${abs.toLocaleString('en-IN', { maximumFractionDigits: 2 })} ${unit}`;
};

export default function BalanceFigure({ amount, cur = '₹', size = 'row', align = 'right', settledAs = 'figure', fmt, className }) {
  const { state, abs, word } = balanceState(amount);
  const t = TONE[state];
  if (state === 'settled' && settledAs === 'pill') {
    return <span role="group" aria-label="Settled" className={cn('inline-block rounded-pill bg-tile px-2.5 py-0.5 text-[12px] font-medium text-body', className)}>Settled</span>;
  }
  return (
    <span role="group" aria-label={balanceLabel(amount, cur)} data-balance={state}
      className={cn('inline-flex flex-col', align === 'right' ? 'items-end text-right' : 'items-start text-left', t.fig, className)}>
      <b aria-hidden="true" className={cn('font-tight font-semibold leading-[1.1] tabular-nums whitespace-nowrap', SIZE[size] || SIZE.row)}>{fmt ? fmt(abs) : money(abs, cur)}</b>
      <span aria-hidden="true" className="mt-0.5 text-[11.5px] leading-tight">{word}</span>
    </span>
  );
}

/**
 * The sale screen strip: what they owe now, and what it becomes with this
 * bill (balance + bill total, nothing paid: the worst case). Needs a client;
 * the caller shows nothing for a walk-in.
 */
export function BalanceStrip({ balance, billTotal = 0, after: afterAmount, nowNote, cur = '₹', fmt, className }) {
  // Same formatter as the cart total next to it (POS: formatCurrency; van sale passes its own).
  const f = fmt || ((n) => formatCurrency(n, cur));
  const now = balanceState(balance);
  // `after` is passed when the caller knows better than balance + bill (an
  // edited bill: lib/editBillAccount); `nowNote` then says what "now" is.
  const afterValue = afterAmount ?? ((Number(balance) || 0) + (Number(billTotal) || 0));
  const after = balanceState(afterValue);
  const AT = TONE[after.state];
  return (
    <div data-testid="balance-strip" className={cn('grid grid-cols-2 overflow-hidden rounded-xl', className)}>
      <div className={cn('px-3 py-2', TONE[now.state].box)}>
        <BalanceFigure amount={balance} cur={cur} size="strip" align="left" fmt={f} />
        {nowNote && <span className="block text-[11px] leading-tight text-body" data-testid="balance-strip-note">{nowNote}</span>}
      </div>
      <div className="px-3 py-2 bg-tile" role="group" aria-label={`After this bill ${balanceLabel(afterValue, cur)}`}>
        <span aria-hidden="true" className="block text-[11.5px] leading-tight text-body">After this bill</span>
        <b aria-hidden="true" className="mt-0.5 block font-tight text-[19px] font-semibold leading-[1.1] tabular-nums text-ink">
          {after.state === 'settled' ? 'Settled' : f(after.abs)}
        </b>
        {after.state !== 'owes' && after.state !== 'settled' && (
          <span aria-hidden="true" className={cn('block text-[11.5px] leading-tight', AT.fig)}>still {after.word.toLowerCase()}</span>
        )}
        {after.state === 'owes' && now.state !== 'owes' && (
          <span aria-hidden="true" className={cn('block text-[11.5px] leading-tight', AT.fig)}>would owe you</span>
        )}
      </div>
    </div>
  );
}
