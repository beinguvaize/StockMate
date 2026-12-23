/**
 * The "saved copy, getting the latest" state, as approved (web canvas boards
 * updating-01 .. updating-06). Presentational only: the state comes from
 * hooks/useFreshness.js, the hold rule from lib/moneyGate.js.
 *
 *   <ReadStatusPill />          top bar: Updating / Up to date / Not up to date
 *   <RefreshBar on />           thin amber line along the top of a card being refreshed
 *   <SavedTag f={freshness} />  next to a rupee total from the saved copy
 *   <RefreshFailedStrip f />    the server's reason and "Try again" above the saved copy
 *   <HeldButton held reason />  a money / stock action waiting for the latest
 */
import React, { useEffect, useState } from 'react';
import { Clock, AlertTriangle, RotateCw } from 'lucide-react';
import { useReadStatus } from '../hooks/useFreshness';
import { savedTime, pillView } from '../lib/updatingView';

const TONE = {
  updating: 'bg-tile text-body',
  stale: 'bg-amber-soft text-amber-text',
  ok: 'bg-good-soft text-good-text',
  calm: 'text-body',
};

export function StatusPill({ status, onRetry }) {
  const v = pillView(status);
  return (
    <span role="status" title={v.title} data-testid="read-status" data-state={v.tone}
      className={`inline-flex items-center gap-[7px] whitespace-nowrap rounded-pill py-[5px] pr-[11px] ${v.tone === 'calm' ? 'pl-0' : 'pl-[9px]'} text-[12.5px] font-medium ${TONE[v.tone]}`}>
      {v.tone === 'updating'
        ? <span className="upd-ring" aria-hidden="true" />
        : <span className={`size-[7px] shrink-0 rounded-pill ${v.tone === 'stale' ? 'bg-amber' : 'bg-good'}`} aria-hidden="true" />}
      <b className="font-tight font-semibold">{v.label}</b>
      {v.small && <small className="text-[12px] opacity-90">{v.small}</small>}
      {v.tone === 'stale' && onRetry && (
        <button type="button" onClick={onRetry} className="ml-1 font-tight font-semibold underline underline-offset-2">Try again</button>
      )}
    </span>
  );
}

/** The top-bar pill over every list held for this shop. */
export function ReadStatusPill() {
  const status = useReadStatus();
  // "Up to date · 1 new payment" shows for about 3 s, then the plain dot.
  const [, tick] = useState(0);
  useEffect(() => {
    if (!status.change) return undefined;
    const t = setTimeout(() => tick((n) => n + 1), Math.max(0, 3000 - (Date.now() - status.change.at)) + 50);
    return () => clearTimeout(t);
  }, [status.change]);
  return <StatusPill status={status} onRetry={status.retry} />;
}

/** A thin amber line along the top of the card being refreshed. Parent must be `relative`. */
export function RefreshBar({ on }) {
  if (!on) return null;
  return <span className="upd-bar" aria-hidden="true"><i /></span>;
}

/** Tag next to a rupee total that comes from the saved copy; null when current. */
export function SavedTag({ f, short = false }) {
  if (!f?.savedCopy) return null;
  // `savedLabel`: the date too, for a copy that can be older than today.
  const at = f.savedLabel || savedTime(f.savedAt);
  const failed = !!f.error && !f.updating;
  // `note`: a figure that is not the server's at all, in its own words.
  const text = f.note ? f.note : short ? (failed ? 'May be out of date' : 'Updating')
    : `${at ? `Saved ${at} · ` : ''}${failed ? 'may be out of date' : 'updating'}`;
  return (
    <span data-testid="saved-tag" className={`inline-flex items-center gap-1.5 ${f.note ? 'whitespace-normal' : 'whitespace-nowrap'} rounded-pill bg-amber-soft px-[9px] py-[3px] align-middle font-tight text-[11.5px] font-semibold text-amber-text`}>
      {failed ? <Clock className="size-3 shrink-0" aria-hidden="true" /> : <span className="upd-ring sm" aria-hidden="true" />}
      {text}
    </span>
  );
}

/** Refresh failed: a calm strip with the server's reason and "Try again". */
export function RefreshFailedStrip({ f, what = 'the latest' }) {
  if (!f?.error || f.updating) return null;
  const at = savedTime(f.savedAt);
  return (
    <div role="alert" data-testid="refresh-failed" className="mb-4 flex items-center gap-3.5 rounded-[14px] bg-amber-soft py-3 pl-3 pr-3.5 text-[13px] leading-normal text-ink-2">
      <span className="grid size-8 shrink-0 place-items-center self-start rounded-pill bg-surface text-amber-text"><AlertTriangle className="size-4" aria-hidden="true" /></span>
      <span className="min-w-0 flex-1">
        <b className="block font-tight text-[13.5px] font-semibold text-ink">Could not get {what} from the server</b>
        {f.savedCopy
          ? <>You are seeing the copy saved on this computer{at ? ` at ${at}` : ''}. Anything added since then is not shown, so figures may be out of date.</>
          : <>Nothing could be loaded yet.</>}
        <span className="mt-1 block text-[12px] text-amber-text">Reason: <code className="rounded-md bg-surface px-1.5 py-px font-mono text-[12px] text-ink-2">{f.error}</code></span>
      </span>
      <button type="button" onClick={f.retry} className="inline-flex shrink-0 items-center gap-1.5 rounded-pill bg-surface px-4 py-2 font-tight text-[13px] font-semibold text-ink shadow-[inset_0_0_0_1px_var(--color-amber-soft)] hover:bg-tile">
        <RotateCw className="size-[15px]" aria-hidden="true" />Try again
      </button>
    </div>
  );
}

/**
 * A money or stock-quantity action, held while the figure it starts from is a
 * saved copy. Stays visible, greyed, with a clock and the reason on hover and
 * (with `inlineReason`) under it. Otherwise renders `children` untouched.
 *
 *   <HeldButton held={gate.held} reason={gate.reason}><Button ...>Record payment</Button></HeldButton>
 */
export function HeldButton({ held, reason, inlineReason = false, className = '', children }) {
  if (!held) return children;
  const child = React.Children.only(children);
  return (
    <span className={`inline-flex flex-col ${className}`} title={reason} data-testid="held-action">
      {React.cloneElement(child, {
        disabled: true,
        'aria-disabled': true,
        'aria-describedby': undefined,
        onClick: undefined,
        title: reason,
        className: `${child.props.className || ''} !cursor-not-allowed !bg-well !text-[#5F646B] !shadow-none`,
        children: <><Clock className="size-[15px]" aria-hidden="true" />{child.props.children}</>,
      })}
      {inlineReason && (
        <span className="mt-2 flex items-start gap-1.5 text-[12.5px] leading-snug text-body">
          <Clock className="mt-0.5 size-3.5 shrink-0 text-amber-text" aria-hidden="true" />{reason}
        </span>
      )}
    </span>
  );
}
