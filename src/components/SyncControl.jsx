/**
 * SyncControl -- the desktop app's ONE sync control in the top bar (approved
 * "one sync" boards A-D, 6 Dec 2026).
 *
 * A dot and one word, the same quiet look the web top bar has. It is a button:
 * click it for the sync menu (state, last synced, waiting to send, auto-sync,
 * Sync now, Sync Diagnostics). It replaces the green pill (the old SyncStatusButton)
 * and the round refresh button that sat beside the dot.
 *
 * Desktop shell (Electron or Tauri), and a web shop with local-first saving
 * switched on, which has a send queue too (lib/offline/mode
 * showsSyncControl). Renders nothing in any other browser, where the top bar
 * shows WebSyncControl.
 *
 * Words and colours come from lib/offline/syncLabels syncControlView. A failed
 * Sync now is not hidden: the engine logs it, refused changes turn the control
 * red ("2 bills not sent") and Sync Diagnostics shows each server reason.
 */
import React, { useEffect, useId, useRef, useState } from 'react';
import { useNavigate, useParams } from 'react-router-dom';
import { Activity, ChevronDown, RefreshCw } from 'lucide-react';
import { useOffline } from '../context/OfflineContext';
import { useOfflineGrace, graceNearlyUp } from '../lib/offline/useOfflineGrace';
import { syncControlView, syncedAgo } from '../lib/offline/syncLabels';
import { showsSyncControl } from '../lib/offline/mode';
import { formatTime, formatShortDateTime } from '../lib/utils';
import { Button } from './ui/button';

// Fill, word colour and dot per state. Quiet "Synced" has no fill until it is
// hovered, focused or open; the louder states always carry theirs.
const TONE = {
  quiet: { btn: 'text-body hover:bg-tile focus-visible:bg-tile aria-expanded:bg-tile', word: 'font-medium', dot: 'bg-good', chev: 'opacity-0 group-hover:opacity-70 group-focus-visible:opacity-70 group-aria-expanded:opacity-70' },
  busy:  { btn: 'bg-amber-soft text-amber-text', word: 'font-tight font-semibold', dot: null, chev: 'opacity-70' },
  wait:  { btn: 'bg-amber-soft text-amber-text', word: 'font-tight font-semibold', dot: 'bg-amber', chev: 'opacity-70' },
  grace: { btn: 'bg-amber-soft text-amber-text', word: 'font-tight font-semibold', dot: 'bg-amber', chev: 'opacity-70' },
  off:   { btn: 'bg-well text-ink-2', word: 'font-tight font-semibold', dot: 'bg-faint', chev: 'opacity-70' },
  bad:   { btn: 'bg-bad-soft text-bad-text', word: 'font-tight font-semibold', dot: 'bg-bad', chev: 'opacity-70' },
};

const Dot = ({ tone, big = false }) => (TONE[tone].dot
  ? <span className={`${big ? 'size-2' : 'size-[7px]'} shrink-0 rounded-pill ${TONE[tone].dot}`} aria-hidden="true" />
  : <span className="upd-ring" aria-hidden="true" />);

function lastSyncedWords(iso) {
  if (!iso) return 'Not yet';
  const ago = syncedAgo(iso);
  return ago ? `${formatTime(iso)} · ${ago}` : formatShortDateTime(iso);
}

export default function SyncControl({ defaultOpen = false }) {
  const {
    online, syncing, lastSyncAt, pendingCount, failedCount = 0, failedBills = 0, pendingBills = 0, sendingSoonCount = 0,
    syncNow, autoSync, setAutoSync, autoSyncIntervalMs,
  } = useOffline();
  const grace = useOfflineGrace();
  const [open, setOpen] = useState(defaultOpen);
  const wrapRef = useRef(null);
  const btnRef = useRef(null);
  const panelId = useId();
  const navigate = useNavigate();
  const { tenantSlug } = useParams();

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
    return () => {
      document.removeEventListener('mousedown', onDown);
      document.removeEventListener('keydown', onKey);
    };
  }, [open]);

  // After the hooks: hooks run in the same order on every render.
  if (!showsSyncControl()) return null;

  const view = syncControlView({ online, syncing, pendingCount, failedCount, failedBills, grace, graceNear: graceNearlyUp(grace), pendingBills, sendingSoonCount });
  const t = TONE[view.tone];
  const ago = syncedAgo(lastSyncAt);
  const everyMin = Math.round((autoSyncIntervalMs || 0) / 60000);
  const canSync = online && !syncing;

  const runSync = () => { setOpen(false); if (canSync) syncNow(); };
  const openDiagnostics = () => {
    setOpen(false);
    navigate(tenantSlug ? `/${tenantSlug}/sync-diagnostics` : '/sync-diagnostics');
  };

  const syncBtn = (variant) => (
    <Button variant={variant} size="sm" className="w-full" onClick={runSync} disabled={!canSync} data-testid="sync-now">
      <RefreshCw className={syncing ? 'animate-spin' : ''} aria-hidden="true" />
      {syncing ? 'Syncing…' : 'Sync now'}
    </Button>
  );
  const diagBtn = (variant, words) => (
    <Button variant={variant} size="sm" className="w-full" onClick={openDiagnostics} data-testid="sync-diagnostics">
      <Activity aria-hidden="true" />{words}
    </Button>
  );

  return (
    <div ref={wrapRef} className="relative inline-flex" data-testid="sync-control" data-tone={view.tone}>
      <button ref={btnRef} type="button"
        onClick={() => setOpen((o) => !o)}
        aria-haspopup="dialog" aria-expanded={open} aria-controls={open ? panelId : undefined}
        aria-label={`Sync: ${view.label}. Open sync menu`}
        title={ago ? `Last synced ${ago}` : 'Not synced yet on this computer'}
        className={`group relative inline-flex items-center gap-[7px] whitespace-nowrap rounded-pill border-0 py-1.5 pl-[9px] ${view.tone === 'quiet' ? 'pr-[11px]' : 'pr-[9px]'} text-[12.5px] transition-colors ${t.btn}`}>
        <Dot tone={view.tone} />
        <b className={t.word} data-testid="sync-control-label">{view.label}</b>
        <ChevronDown className={`-ml-0.5 size-3 transition-opacity ${t.chev}`} strokeWidth={2.2} aria-hidden="true" />
      </button>
      {/* The state, announced when it changes (the button's own name is read
          only when it is focused). */}
      <span role="status" className="sr-only">{`Sync: ${view.label}`}</span>

      {open && (
        <div id={panelId} role="dialog" aria-label="Sync" data-testid="sync-menu"
          className="absolute right-[-6px] top-[calc(100%+10px)] z-[130] w-[300px] overflow-hidden rounded-[14px] bg-surface text-left shadow-[0_0_0_1px_rgba(17,20,24,0.07),0_18px_48px_-12px_rgba(17,20,24,0.28)]">
          <div className="flex items-center gap-[9px] px-4 pt-3.5 pb-2.5">
            <Dot tone={view.tone} big />
            <h4 className="m-0 font-tight text-[14.5px] font-semibold text-ink">{view.label}</h4>
            <small className="ml-auto text-[12px] text-mute">{online ? 'Online' : 'Offline'}</small>
          </div>
          {view.notSent && (
            <div className="mx-3 mb-1.5 rounded-[10px] bg-bad-soft px-[11px] py-[9px] text-[12.5px] leading-[1.42] text-bad-text" data-testid="sync-refused">
              <b className="mb-px block font-tight text-[13px] font-semibold">The server refused {failedCount === 1 ? 'it' : 'them'}.</b>
              {failedCount === 1 ? 'It stays' : 'They stay'} on this computer and {failedCount === 1 ? 'is' : 'are'} tried again with every sync. Do not enter {failedCount === 1 ? 'it' : 'them'} a second time. Open Sync Diagnostics to see why.
            </div>
          )}
          <div className="flex items-center justify-between gap-2.5 border-t border-sep px-4 py-[9px] text-[13px]">
            <span className="text-body">Last synced</span>
            <b className="font-tight font-semibold text-ink tabular-nums">{lastSyncedWords(lastSyncAt)}</b>
          </div>
          <div className="flex items-center justify-between gap-2.5 border-t border-sep px-4 py-[9px] text-[13px]">
            <span className="text-body">Waiting to send</span>
            <b className={`font-tight font-semibold tabular-nums ${view.waiting > 0 ? 'text-amber-text' : 'text-ink'}`} data-testid="sync-waiting">{view.waiting}</b>
          </div>
          <div className="flex items-center gap-2.5 border-t border-sep px-4 py-2.5">
            <div className="flex-1">
              <b className="block font-tight text-[13px] font-semibold text-ink">Auto-sync</b>
              <small className="text-[12px] text-mute">Every {everyMin} minutes</small>
            </div>
            <button type="button" role="switch" aria-checked={!!autoSync} aria-label="Auto-sync"
              onClick={() => setAutoSync(!autoSync)}
              className={`relative h-5 w-[34px] shrink-0 rounded-pill transition-colors ${autoSync ? 'bg-good' : 'bg-faint'}`}>
              <span className={`absolute top-0.5 left-0.5 size-4 rounded-full bg-white shadow-[0_1px_2px_rgba(0,0,0,0.2)] transition-transform ${autoSync ? 'translate-x-3.5' : ''}`} />
            </button>
          </div>
          <div className="flex flex-col gap-1.5 border-t border-sep bg-tile px-4 pt-3 pb-3.5">
            {view.notSent
              ? <>{diagBtn('destructive', 'Open Sync Diagnostics')}{syncBtn('outline')}</>
              : <>{syncBtn('dark')}{diagBtn('outline', 'Sync Diagnostics')}</>}
          </div>
        </div>
      )}
    </div>
  );
}
