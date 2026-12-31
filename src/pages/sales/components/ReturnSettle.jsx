import React from 'react';
import { Seg } from '../../../components/documents/DocParts';
import { cn } from '../../../lib/utils';
import { money } from '../../../lib/clientView';
import { REFUND_METHODS, refundBreakdown, overLimit } from '../../../lib/clientRefund';

/**
 * "How do you settle this?" (cash-refund mockup Web 1) and "Money back"
 * (Web 6): the section under Date and Reason in the Return items dialog.
 * Presentational: every value and handler is passed in by SalesReturnForm.
 *
 *   walkIn      no client: Money back, method only, amount fixed
 *   state       lib/clientRefund settleState()
 *   choice      'credit' | 'back'
 *   limit       client_refund_limit for this return (server figure)
 *   unsure      the value can still change (the bill is not checked)
 *   serverLine  the server's over-limit refusal, in its words
 */
export default function ReturnSettle({
  walkIn, value, cur = '₹', state, choice, onChoice, method, onMethod, amount, onAmount,
  limit, owingOn = [], clientName = '', balance = null, serverLine = '', onRetryLimit, disabled = false, unsure = false,
}) {
  if (walkIn) {
    return (
      <section className="mt-4 rounded-[14px] border border-line px-4 py-3.5" aria-label="Money back">
        <h4 className="font-tight text-[14px] font-semibold text-ink">Money back</h4>
        <div className="mt-2.5 grid gap-3 sm:grid-cols-2">
          <div>
            <span className={LABEL}>Paid with</span>
            <Seg value={method} onChange={(v) => !disabled && onMethod(v)} options={REFUND_METHODS} ariaLabel="Paid with" />
          </div>
          <div>
            <span className={LABEL}>Amount</span>
            <div className="flex h-[46px] items-center justify-between rounded-xl bg-tile px-3.5">
              <span className="text-[12.5px] text-body">Goes back to the customer</span>
              <b className="font-tight text-[15px] font-semibold tabular-nums" data-testid="walkin-amount">{unsure ? 'About ' : ''}{money(value, cur)}</b>
            </div>
          </div>
        </div>
        <p className="mt-2.5 text-[12.5px] text-body">A walk-in has no account to keep credit on, so the full return value goes back.</p>
      </section>
    );
  }

  if (!state || state.mode === 'nothing') return null;

  const header = (
    <h4 className="flex items-center gap-2 font-tight text-[14px] font-semibold text-ink">
      How do you settle this?
      <span className="rounded-pill bg-amber-soft px-2 py-px font-tight text-[10.5px] font-semibold text-amber-text">New</span>
    </h4>
  );

  if (state.mode === 'owes') {
    const before = balance;
    const after = balance != null ? Math.round((balance - value) * 100) / 100 : null;
    return (
      <section className="mt-4 rounded-[14px] border border-line px-4 py-3.5" aria-label="How do you settle this?">
        {header}
        <div className="mt-2.5 rounded-2xl bg-surface px-3.5 py-3 shadow-[inset_0_0_0_2px_var(--color-amber)]" data-testid="settle-owes">
          <b className="block font-tight text-[14px] font-semibold">Take it off what they owe</b>
          <small className="mt-0.5 block text-[12.5px] text-body">{clientName ? `${clientName} still owes on their account` : 'They still owe on their account'}</small>
          {before != null && before > 0 && (
            <div className="mt-2 flex items-center justify-between border-t border-sep pt-2 text-[13px]">
              <span className="text-body">Owes you</span>
              <span className="font-tight font-semibold tabular-nums">
                <s className="mr-2 font-medium text-mute">{money(before, cur)}</s>{money(Math.max(0, after), cur)}
              </span>
            </div>
          )}
        </div>
        <p className="mt-2.5 text-[12.5px] text-body" role="note">{state.reason}</p>
      </section>
    );
  }

  const canGiveBack = state.mode === 'choice';
  const over = choice === 'back' && overLimit(amount, limit);
  const lines = choice === 'back' && canGiveBack ? refundBreakdown({ value, limit, amount, method, owingOn }) : [];

  return (
    <section className="mt-4 rounded-[14px] border border-line px-4 py-3.5" aria-label="How do you settle this?">
      {header}
      <div role="radiogroup" aria-label="How do you settle this?" className="mt-2.5 grid gap-2.5 sm:grid-cols-2">
        <Card on={choice === 'credit'} onClick={() => !disabled && onChoice('credit')}
          title="Keep as credit on their account" sub="Used against their next bill" />
        {canGiveBack ? (
          <Card on={choice === 'back'} onClick={() => !disabled && onChoice('back')}
            title="Give money back now" sub={`Up to ${money(limit, cur)}`} />
        ) : (
          <div className="rounded-2xl bg-tile px-3.5 py-3" data-testid="giveback-unavailable">
            <b className="block font-tight text-[14px] font-semibold text-body">Give money back now</b>
            <small className="mt-0.5 block text-[12.5px] text-body">
              {state.mode === 'checking' ? 'Checking how much can go back…' : state.reason}
            </small>
            {state.retry && onRetryLimit && (
              <button type="button" onClick={onRetryLimit} className="mt-1 font-tight text-[12.5px] font-semibold text-amber-text underline underline-offset-2">Try again</button>
            )}
          </div>
        )}
      </div>

      {choice === 'back' && canGiveBack && (
        <>
          <div className="mt-3 grid gap-3 sm:grid-cols-2">
            <div>
              <span className={LABEL}>Paid with</span>
              <Seg value={method} onChange={(v) => !disabled && onMethod(v)} options={REFUND_METHODS} ariaLabel="Paid with" />
            </div>
            <div>
              <div className="flex items-center justify-between">
                <label htmlFor="ret-refund-amount" className={LABEL}>Amount</label>
                <button type="button" disabled={disabled} onClick={() => onAmount(String(limit))}
                  className="mb-1.5 font-tight text-[12.5px] font-semibold text-amber-text hover:underline underline-offset-4">
                  {over ? `Use ${money(limit, cur)}` : `Fill ${money(limit, cur)}`}
                </button>
              </div>
              <div className={cn('flex h-[46px] items-center gap-2 rounded-xl px-3.5 shadow-[inset_0_0_0_1px_var(--color-line)] focus-within:shadow-[inset_0_0_0_2px_var(--color-ink)]',
                over && '!shadow-[inset_0_0_0_2px_var(--color-bad)]')}>
                <span className="font-tight text-[16px] text-mute">{cur}</span>
                <input id="ret-refund-amount" type="number" step="0.01" min="0" inputMode="decimal" value={amount} disabled={disabled}
                  aria-invalid={over || undefined}
                  onChange={(e) => onAmount(e.target.value)}
                  className="w-full bg-transparent font-tight text-[20px] font-semibold tabular-nums outline-none placeholder:text-faint" placeholder="0" />
              </div>
            </div>
          </div>
          {(over || serverLine) && (
            <p role="alert" className="mt-2 text-[12.5px] font-medium text-bad-text" data-testid="over-limit">
              {serverLine || `Only ${money(limit, cur)} can go back. Lower the amount.`}
            </p>
          )}
          <div className="mt-3 rounded-xl bg-tile px-3.5 py-2.5 text-[13px] text-ink-2" data-testid="refund-breakdown">
            {lines.map((l) => (
              <div key={l.key} className={cn('flex justify-between py-[3px]', l.tone === 'out' && 'mt-1 border-t border-[#E9E8E5] pt-[7px]', l.tone === 'mute' && 'text-body')}>
                <span>{l.label}</span>
                <b className={cn('font-tight text-[13.5px] font-semibold tabular-nums', l.tone === 'out' && 'text-out')}>
                  {l.amount < 0 ? `−${money(-l.amount, cur)}` : money(l.amount, cur)}
                </b>
              </div>
            ))}
          </div>
        </>
      )}
    </section>
  );
}

const LABEL = 'block mb-1.5 font-tight text-[12.5px] font-semibold text-ink-2';

const Card = ({ on, onClick, title, sub }) => (
  <button type="button" data-card role="radio" aria-checked={on} onClick={onClick}
    className={cn('m-press flex items-start gap-2.5 rounded-2xl px-3.5 py-3 text-left transition-shadow',
      on ? 'bg-[#FFFBF5] shadow-[inset_0_0_0_2px_var(--color-amber)]' : 'bg-surface shadow-[inset_0_0_0_1.5px_#E6E5E2]')}>
    <span aria-hidden="true" className={cn('mt-0.5 h-[18px] w-[18px] flex-none rounded-full',
      on ? 'shadow-[inset_0_0_0_6px_var(--color-amber)]' : 'shadow-[inset_0_0_0_1.5px_#C9CCD0]')} />
    <span className="min-w-0 flex-1">
      <b className="block font-tight text-[14px] font-semibold text-ink">{title}</b>
      <small className="mt-0.5 block text-[12.5px] leading-snug text-body">{sub}</small>
    </span>
  </button>
);
