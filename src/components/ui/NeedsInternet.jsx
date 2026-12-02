import React from 'react';
import { RotateCw } from 'lucide-react';
import { cn } from '../../lib/utils';
import { WORDS, reasonOf } from '../../lib/needsInternet';
import { RefreshBar } from '../UpdatingState';

/**
 * "Needs internet": what a figure that is only right with the internet shows
 * instead of a number (approved mockup offline-message, boards A to E).
 *
 *   <NeedsInternetPage   />  the whole content area (A offline, D failed)
 *   <NeedsInternetChip   />  in place of one figure (B: Dashboard tile, row)
 *   <NeedsInternetBlock  />  in place of a big-figure card (C: employee)
 *
 * Each takes `state` from lib/needsInternet.readState: 'offline', 'failed' or
 * 'getting' (reading again). Grey, not red: offline is not a fault. Never a
 * figure, never a zero. A failed read keeps its real reason on screen
 * ("Details") and offers Try again; offline offers nothing to press, the
 * figure comes back by itself when the internet does (board E).
 */

/** Wi-fi with a line through it, as drawn. */
export const WifiOffIcon = ({ className }) => (
  <svg viewBox="0 0 24 24" aria-hidden="true" className={cn('fill-none stroke-current [stroke-linecap:round] [stroke-linejoin:round]', className)} strokeWidth="1.9">
    <path d="M3 3l18 18" /><path d="M8.5 16.4a5 5 0 017 0" /><path d="M5 12.9a10 10 0 015.2-2.7M14.6 10.4A10 10 0 0119 12.9" />
    <path d="M1.8 9.3a15 15 0 015.1-3M11 4.6a15 15 0 0111.2 4.7" /><path d="M12 20h.01" />
  </svg>
);

const WarnIcon = ({ className }) => (
  <svg viewBox="0 0 24 24" aria-hidden="true" className={cn('fill-none stroke-current [stroke-linecap:round] [stroke-linejoin:round]', className)} strokeWidth="1.8">
    <path d="M12 3l10 18H2z" /><path d="M12 10v4M12 17.5h.01" />
  </svg>
);

const Ring = () => <span className="upd-ring" aria-hidden="true" />;

/** The Details line: small, grey, the real reason. */
export const Details = ({ error, className }) => {
  const reason = reasonOf(error);
  if (!reason) return null;
  return (
    <span data-testid="ni-details" className={cn('text-[12px] text-mute', className)}>
      {WORDS.details}{' '}
      <code className="rounded-md bg-surface px-1.5 py-px font-mono text-[12px] text-ink-2 shadow-[0_0_0_1px_var(--color-line)]">{reason}</code>
    </span>
  );
};

/** Board A (offline) / D (failed), for a whole page's content area. */
export function NeedsInternetPage({ state, words, error, onRetry, className }) {
  const failed = state === 'failed';
  const getting = state === 'getting';
  return (
    <div role={failed ? 'alert' : 'status'} data-testid="ni-page" data-state={state}
      className={cn('relative grid justify-items-center overflow-hidden rounded-[14px] bg-tile px-6 pt-[72px] pb-[76px] text-center', className)}>
      <RefreshBar on={getting} />
      <span className={cn('mb-4 grid size-[52px] place-items-center rounded-pill',
        failed ? 'bg-bad-soft text-bad-text' : 'bg-surface text-ink-2 shadow-[0_0_0_1px_var(--color-line)]')}>
        {failed ? <WarnIcon className="size-6" /> : <WifiOffIcon className="size-6" />}
      </span>
      <h3 className="font-tight text-[18px] font-semibold tracking-[-0.01em] text-ink">{failed ? words.failedTitle : words.offlineTitle}</h3>
      <p className="mt-1.5 max-w-[46ch] text-[14px] text-body">{failed ? words.failedText : words.offlineText}</p>
      {failed ? (
        <>
          <button type="button" onClick={onRetry}
            className="m-press mt-[18px] inline-flex items-center gap-1.5 rounded-pill bg-ink px-4 py-2 font-tight text-[13px] font-semibold text-white hover:opacity-90">
            <RotateCw className="size-[15px]" aria-hidden="true" />{WORDS.chip.retry}
          </button>
          <Details error={error} className="mt-3.5" />
        </>
      ) : (
        <>
          <span className="mt-[18px] inline-flex items-center gap-2 font-tight text-[13px] font-medium text-body">
            {getting ? <><Ring />{WORDS.chip.getting}</>
              : <><i className="size-[7px] rounded-pill bg-faint shadow-[0_0_0_4px_rgba(183,188,194,.25)]" aria-hidden="true" />{WORDS.wait}</>}
          </span>
          <p className="mt-[22px] border-t border-line pt-3.5 text-[12.5px] text-mute">{WORDS.stillWorks}</p>
        </>
      )}
    </div>
  );
}

/**
 * Board B, for one figure: a small grey chip where the number was. `size`
 * 'row' is the slightly smaller one for a list row (Stock turnover).
 */
export function NeedsInternetChip({ state, size = 'tile', className }) {
  if (state === 'getting') {
    return (
      <span data-testid="ni-chip" data-state="getting"
        className={cn('inline-flex items-center gap-[7px] whitespace-nowrap font-tight text-[13px] font-medium text-body', className)}>
        <Ring />{WORDS.chip.getting}
      </span>
    );
  }
  const row = size === 'row';
  return (
    <span data-testid="ni-chip" data-state={state}
      className={cn('inline-flex w-max items-center gap-[7px] whitespace-nowrap rounded-pill bg-well font-tight font-semibold leading-[1.2] text-ink-2',
        row ? 'py-1 pr-[11px] pl-2 text-[12.5px]' : 'py-[5px] pr-3 pl-[9px] text-[13px]', className)}>
      {state === 'failed'
        ? <WarnIcon className={cn('text-body', row ? 'size-3.5' : 'size-[15px]')} />
        : <WifiOffIcon className={cn('text-body', row ? 'size-3.5' : 'size-[15px]')} />}
      {state === 'failed' ? WORDS.chip.failed : WORDS.chip.offline}
    </span>
  );
}

/**
 * The line under a chip: what is missing (offline), or Try again with the
 * reason (failed). The reason stays on screen, not only in a tooltip.
 */
export function NeedsInternetSub({ state, text, error, onRetry }) {
  if (state === 'failed') {
    return (
      <span className="inline-flex min-w-0 items-center gap-1.5" title={reasonOf(error) || undefined}>
        {onRetry && (
          <button type="button" onClick={(e) => { e.stopPropagation(); onRetry(); }}
            className="font-tight font-semibold text-ink-2 underline underline-offset-2">{WORDS.chip.retry}</button>
        )}
        <Details error={error} className="truncate" />
      </span>
    );
  }
  return <span>{text}</span>;
}

/** Board C: a big-figure card's body when the figure needs the internet. */
export function NeedsInternetBlock({ state, text, error, onRetry, className }) {
  const failed = state === 'failed';
  const getting = state === 'getting';
  return (
    <div data-testid="ni-block" data-state={state}
      className={cn('relative mt-4 flex max-w-[400px] items-center gap-3 overflow-hidden rounded-xl bg-tile py-3 pr-4 pl-3.5', className)}>
      <RefreshBar on={getting} />
      {getting ? <Ring /> : failed ? <WarnIcon className="size-5 shrink-0 text-body" /> : <WifiOffIcon className="size-5 shrink-0 text-body" />}
      <span className="min-w-0">
        <b className="block font-tight text-[15px] font-semibold text-ink-2">
          {getting ? WORDS.chip.getting : failed ? WORDS.chip.failed : WORDS.chip.offline}
        </b>
        {failed ? (
          <small className="mt-px flex flex-wrap items-center gap-1.5 text-[13px] text-body">
            {onRetry && <button type="button" onClick={onRetry} className="font-tight font-semibold text-ink-2 underline underline-offset-2">{WORDS.chip.retry}</button>}
            <Details error={error} />
          </small>
        ) : !getting && <small className="mt-px block text-[13px] text-body">{text}</small>}
      </span>
    </div>
  );
}
