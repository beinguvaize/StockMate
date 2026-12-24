/**
 * WebSyncControl -- the web top bar's ONE status control, in a browser
 * (approved websync boards 01-04, 6 Dec 2026).
 *
 * The read status of what is on screen (lib/tableStore via useReadStatus):
 * "Up to date", "Updating · saved 10:12 am", "Not up to date", "Offline". It
 * is a button: click it for a small menu with only what is real in a browser
 * -- the state, Online / No internet, when the page was last read, the
 * server's reason when a check failed, and one action: "Refresh now" (or "Try
 * again"). No auto-sync, nothing waiting to send, no Sync Diagnostics, no days
 * left: a browser keeps no bills to send later.
 *
 * Refresh now re-reads every list on the page through the shared read store
 * and every read outside it (ledger, Day Book, reports, the Dashboard's
 * balances, KPIs and P&L: hooks/usePageRead; lib/refreshNow). It
 * replaces the round top-bar refresh button and the Dashboard's Refresh
 * button. A failed refresh is not hidden: the control turns "Not up to date"
 * and the menu shows the server's reason.
 *
 * The desktop app, and a web shop on the local-first test list, show
 * SyncControl instead (AppLayout, lib/offline/mode showsSyncControl). Look and
 * behaviour follow SyncControl: same pill, menu, Escape / outside click.
 */
import React, { useEffect, useId, useRef, useState, useSyncExternalStore } from 'react';
import { ChevronDown, RefreshCw } from 'lucide-react';
import { useOffline } from '../context/OfflineContext';
import { useReadStatus } from '../hooks/useFreshness';
import { useRefillNote } from '../hooks/useNeedsInternet';
import { refreshNow, pageReads } from '../lib/refreshNow';

const subscribePages = (fn) => pageReads.subscribe(fn);
const pagesVersion = () => pageReads.version;
import { webSyncView, savedTime, lastUpdatedWords } from '../lib/updatingView';
import { Button } from './ui/button';

// Fill, word colour and dot per state (websync.css). Quiet "Up to date" has
// no fill until it is hovered, focused or open; the others always carry theirs.
const TONE = {
  calm:  { btn: 'text-body hover:bg-tile focus-visible:bg-tile aria-expanded:bg-tile', word: 'font-medium', dot: 'bg-good', chev: 'opacity-0 group-hover:opacity-70 group-focus-visible:opacity-70 group-aria-expanded:opacity-70' },
  news:  { btn: 'bg-good-soft text-good-text', word: 'font-tight font-semibold', dot: 'bg-good', chev: 'opacity-70' },
  upd:   { btn: 'bg-tile text-body', word: 'font-tight font-semibold', dot: null, chev: 'opacity-70' },
  stale: { btn: 'bg-amber-soft text-amber-text', word: 'font-tight font-semibold', dot: 'bg-amber', chev: 'opacity-70' },
  off:   { btn: 'bg-well text-ink-2', word: 'font-tight font-semibold', dot: 'bg-faint', chev: 'opacity-70' },
};

const Dot = ({ tone, big = false }) => (TONE[tone].dot
  ? <span className={`${big ? 'size-2' : 'size-[7px]'} shrink-0 rounded-pill ${TONE[tone].dot}`} aria-hidden="true" />
  : <span className="upd-ring" aria-hidden="true" />);

export default function WebSyncControl({ defaultOpen = false }) {
  const { online } = useOffline();
  const status = useReadStatus();
  // Readers outside the shared store move "Last updated" too.
  useSyncExternalStore(subscribePages, pagesVersion, pagesVersion);
  const refill = useRefillNote();
  const [open, setOpen] = useState(defaultOpen);
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState(null);
  const [, tick] = useState(0);
  const wrapRef = useRef(null);
  const btnRef = useRef(null);
  const live = useRef(true);
  const panelId = useId();

  // Set on every mount: StrictMode mounts, unmounts and mounts again.
  useEffect(() => { live.current = true; return () => { live.current = false; }; }, []);

  // Escape and a click outside close the menu. Escape hands focus back to
  // the control so the keyboard user is where they started.
  useEffect(() => {
    if (!open) return undefined;
    const onDown = (e) => {
      if (wrapRef.current && !wrapRef.current.contains(e.target)) setOpen(false);
    };
    const onKey = (e) => {
      if (e.key === 'Escape') { setOpen(false); btnRef.current?.focus?.(); }
    };
    document.addEventListener('mousedown', onDown);
    document.addEventListener('keydown', onKey);
    // "2 min ago" keeps counting while the menu is open.
    const t = setInterval(() => tick((n) => n + 1), 30_000);
    return () => {
      document.removeEventListener('mousedown', onDown);
      document.removeEventListener('keydown', onKey);
      clearInterval(t);
    };
  }, [open]);

  // "Up to date · 2 new sales" shows for about 3 s, then the quiet look.
  useEffect(() => {
    if (!status.change) return undefined;
    const t = setTimeout(() => tick((n) => n + 1), Math.max(0, 3000 - (Date.now() - status.change.at)) + 50);
    return () => clearTimeout(t);
  }, [status.change]);

  const view = webSyncView({ online, status, refill, busy, failure });
  const t = TONE[view.tone];
  // Every list and read on the page, oldest first; null when any is unknown.
  const readAt = pageReads.readAt();
  const stale = view.tone === 'stale';

  // The menu stays open: the result (or the server's reason) shows in place.
  const runRefresh = async () => {
    if (!online || busy) return;
    setBusy(true);
    setFailure(null);
    let res;
    try {
      res = await refreshNow();
    } catch (err) {
      console.error('[WebSyncControl] Refresh now failed:', err);
      res = { ok: false, error: err?.message || 'The server did not answer.' };
    }
    if (!live.current) return;
    setBusy(false);
    setFailure(res.ok ? null : res.error);
  };

  const at = savedTime(status.savedAt);
  const title = readAt != null ? `Last updated ${savedTime(readAt)}` : view.label;

  return (
    <div ref={wrapRef} className="relative inline-flex" data-testid="web-sync-control" data-tone={view.tone}>
      <button ref={btnRef} type="button"
        onClick={() => setOpen((o) => !o)}
        aria-haspopup="dialog" aria-expanded={open} aria-controls={open ? panelId : undefined}
        aria-label={`${view.label}${view.small ? `, ${view.small}` : ''}. Open status menu`}
        title={title}
        className={`group relative inline-flex items-center gap-[7px] whitespace-nowrap rounded-pill border-0 py-1.5 pl-[9px] ${view.tone === 'calm' ? 'pr-[11px]' : 'pr-[9px]'} text-[12.5px] transition-colors ${t.btn}`}>
        <Dot tone={view.tone} />
        <b className={t.word} data-testid="web-sync-label">{view.label}</b>
        {view.small && <small className="text-[12px] font-medium opacity-90">{view.small}</small>}
        <ChevronDown className={`-ml-0.5 size-3 transition-opacity ${t.chev}`} strokeWidth={2.2} aria-hidden="true" />
      </button>
      {/* The state, announced when it changes. */}
      <span role="status" className="sr-only">{view.label}</span>

      {open && (
        <div id={panelId} role="dialog" aria-label="Status" data-testid="web-sync-menu"
          className="absolute right-[-6px] top-[calc(100%+10px)] z-[130] w-[300px] overflow-hidden rounded-[14px] bg-surface text-left shadow-[0_0_0_1px_rgba(17,20,24,0.07),0_18px_48px_-12px_rgba(17,20,24,0.28)]">
          <div className="flex items-center gap-[9px] px-4 pt-3.5 pb-2.5">
            <Dot tone={view.tone} big />
            <h4 className="m-0 font-tight text-[14.5px] font-semibold text-ink">{view.word}</h4>
            <small className="ml-auto text-[12px] text-mute">{online ? 'Online' : 'No internet'}</small>
          </div>

          {stale && (
            <div className="mx-3 mb-1.5 rounded-[10px] bg-amber-soft px-[11px] py-[9px] text-[12.5px] leading-[1.42] text-amber-text" data-testid="web-sync-reason">
              <b className="mb-px block font-tight text-[13px] font-semibold">Could not get the latest from the server.</b>
              {status.savedAt != null
                ? <>You are seeing the copy saved on this computer{at ? ` at ${at}` : ''}. Payments and stock changes wait until it is confirmed.</>
                : <>What is on screen may be out of date.</>}
              {view.error && (
                <span className="mt-[5px] block">
                  <code className="inline-block rounded-md bg-surface px-1.5 py-px font-mono text-[11.5px] font-medium text-ink-2">Reason: {view.error}</code>
                </span>
              )}
            </div>
          )}
          {view.tone === 'off' && (
            <div className="mx-3 mb-1.5 rounded-[10px] bg-well px-[11px] py-[9px] text-[12.5px] leading-[1.42] text-ink-2" data-testid="web-sync-offline">
              <b className="mb-px block font-tight text-[13px] font-semibold text-ink">Nothing can be saved until the internet is back.</b>
              The browser keeps no bills to send later. You can still look at what is on screen.
            </div>
          )}

          {readAt != null && (
            <div className="flex items-center justify-between gap-2.5 border-t border-sep px-4 py-[9px] text-[13px]">
              <span className="text-body">Last updated</span>
              <b className="font-tight font-semibold text-ink tabular-nums" data-testid="web-sync-last">{lastUpdatedWords(readAt)}</b>
            </div>
          )}
          {!stale && view.tone !== 'off' && (
            <div className="border-t border-sep px-4 pt-[9px] pb-[11px] text-[12.5px] leading-[1.45] text-body">
              Gets the latest by itself when you come back to this tab and after you save.
            </div>
          )}

          <div className="border-t border-sep bg-tile px-4 pt-3 pb-3.5">
            {online ? (
              <Button variant="dark" size="sm" className="w-full" onClick={runRefresh} disabled={busy} data-testid="web-refresh-now">
                <RefreshCw className={busy ? 'animate-spin' : ''} aria-hidden="true" />
                {busy ? 'Refreshing…' : stale ? 'Try again' : 'Refresh now'}
              </Button>
            ) : (
              <Button variant="secondary" size="sm" className="w-full disabled:opacity-100 text-[#6B7079]" onClick={runRefresh} disabled data-testid="web-refresh-now">
                <RefreshCw aria-hidden="true" />Refresh now · needs internet
              </Button>
            )}
          </div>
        </div>
      )}
    </div>
  );
}
