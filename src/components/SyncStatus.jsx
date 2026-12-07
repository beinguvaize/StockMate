/**
 * components/SyncStatus.jsx
 * Compact sync-status indicator for the app header.
 *
 * Shows: colored online/offline dot, pending-writes badge, relative last-sync time,
 * and a manual "sync now" button that spins while syncing.
 *
 * Designed to sit in a flex container in the Navbar without breaking existing layout.
 */

import React, { useState, useEffect } from 'react';
import { RefreshCw, Wifi, WifiOff } from 'lucide-react';
import { useOffline } from '../context/OfflineContext.jsx';
import { useOfflineGrace } from '../lib/offline/useOfflineGrace.js';
import { failedLabel } from '../lib/offline/syncLabels';
import { Button } from './ui/button';
import { ReadStatusPill } from './UpdatingState';
import { localFirstEnabled } from '../lib/offline/mode.js';
import { useRefillNote } from '../hooks/useNeedsInternet';

function useRelativeTime(isoTs) {
  const [label, setLabel] = useState('');

  useEffect(() => {
    if (!isoTs) {
      setLabel('never');
      return;
    }

    const update = () => {
      const diffSec = Math.floor((Date.now() - new Date(isoTs).getTime()) / 1000);
      if (diffSec < 10) setLabel('just now');
      else if (diffSec < 60) setLabel(`${diffSec}s ago`);
      else if (diffSec < 3600) setLabel(`${Math.floor(diffSec / 60)}m ago`);
      else setLabel(`${Math.floor(diffSec / 3600)}h ago`);
    };

    update();
    const id = setInterval(update, 15_000);
    return () => clearInterval(id);
  }, [isoTs]);

  return label;
}

export default function SyncStatus({ variant = 'pill' }) {
  const { online, syncing, lastSyncAt, pendingCount, failedCount = 0, failedBills = 0, syncNow } = useOffline();
  const notSent = failedLabel(failedCount, failedBills);
  const relTime = useRelativeTime(lastSyncAt);
  const grace = useOfflineGrace();
  // A "needs internet" figure just filled in again (board E): "Up to date ·
  // cash balance updated" for about 3 s, then the usual dot.
  const refill = useRefillNote();

  // Web redesign top bar: a dot and one word ("Synced" / "Offline"), the
  // same state, tooltip and manual sync as the pill below. Replaces the old
  // dashboard "System Status" dot.
  // Web (no outbox): the dot is the read status of what is on screen --
  // Updating / Up to date / Not up to date (lib/tableStore). Offline still
  // says Offline; desktop keeps its sync status below.
  if (variant === 'bar' && refill && online && !pendingCount && !notSent && !syncing) {
    return (
      <div className="flex items-center gap-2">
        <span role="status" data-testid="refill-note"
          className="inline-flex items-center gap-[7px] whitespace-nowrap rounded-pill bg-good-soft py-[5px] pr-[11px] pl-[9px] text-[12.5px] font-medium text-good-text">
          <span className="size-[7px] shrink-0 rounded-pill bg-good" aria-hidden="true" />
          <b className="font-tight font-semibold">Up to date · {refill.text}</b>
        </span>
      </div>
    );
  }

  if (variant === 'bar' && online && !localFirstEnabled() && !pendingCount && !notSent) {
    return <div className="flex items-center gap-2"><ReadStatusPill /></div>;
  }

  if (variant === 'bar') {
    const label = syncing ? 'Syncing' : online ? 'Synced' : grace ? `Offline, ${grace.daysLeft} days left` : 'Offline';
    return (
      <div className="flex items-center gap-2">
        <div className="relative group flex items-center gap-1.5 text-[12.5px] text-body cursor-default whitespace-nowrap"
          title={online ? 'Connected and syncing' : 'Working offline'} data-testid="sync-status">
          <span className={`size-[7px] rounded-pill shrink-0 ${syncing ? 'bg-amber animate-pulse' : online ? 'bg-good' : 'bg-faint'}`} />
          <span>{label}</span>
          {notSent && (
            <span className="rounded-pill bg-red-50 px-1.5 py-px font-tight text-[11px] font-semibold text-red-700 tabular-nums">
              {notSent}
            </span>
          )}
          {pendingCount > 0 && (
            <span className="rounded-pill bg-amber-soft px-1.5 py-px font-tight text-[11px] font-semibold text-amber-text tabular-nums">
              {pendingCount > 99 ? '99+' : pendingCount} to send
            </span>
          )}
          <div className="absolute top-full right-0 mt-2 w-48 bg-surface rounded-lg border border-line shadow-xl p-3 opacity-0 group-hover:opacity-100 transition-opacity pointer-events-none z-[130]">
            <p className="font-tight text-[12px] font-semibold text-ink mb-1">{online ? 'Online' : 'Offline'}</p>
            {notSent && (
              <p className="text-[12px] text-red-700 mb-1">{notSent}. The server refused {failedCount === 1 ? 'it' : 'them'}: see Sync Diagnostics.</p>
            )}
            {pendingCount > 0 && (
              <p className="text-[12px] text-amber-text mb-1">{pendingCount} change{pendingCount !== 1 ? 's' : ''} waiting to send</p>
            )}
            <div className="flex items-center justify-between pt-2 border-t border-sep text-[11.5px]">
              <span className="text-mute">Last sync</span>
              <span className="font-semibold text-ink">{relTime}</span>
            </div>
          </div>
        </div>
        <Button variant="secondary" size="icon-sm" onClick={syncNow} disabled={syncing} title="Sync now" aria-label="Sync now">
          <RefreshCw className={syncing ? 'animate-spin' : ''} />
        </Button>
      </div>
    );
  }

  const dotColor = online ? 'bg-emerald-500' : 'bg-gray-400';
  const ringColor = online ? 'bg-emerald-50 border-emerald-100' : 'bg-muted border-border';
  const textColor = online ? 'text-emerald-600' : 'text-muted-foreground';

  return (
    <div className="flex items-center gap-2">
      {/* Status pill */}
      <div
        className={`relative flex items-center gap-1.5 px-2.5 py-1 rounded-full border ${ringColor} shadow-sm group cursor-default`}
        title={online ? 'Connected to cloud' : 'Working offline'}
      >
        {/* Dot */}
        <span className={`w-1.5 h-1.5 rounded-full flex-shrink-0 ${dotColor} ${syncing ? 'animate-pulse' : ''}`} />

        {/* Label */}
        <span className={`text-[10px] font-bold ${textColor} leading-none`}>
          {syncing ? 'Syncing…' : online ? 'Live' : grace ? `Offline · ${grace.daysLeft} days left` : 'Offline'}
        </span>

        {/* Pending badge */}
        {pendingCount > 0 && (
          <span className="ml-0.5 bg-accent-signature/70 text-white text-[9px] font-bold px-1.5 py-0.5 rounded-full leading-none">
            {pendingCount > 99 ? '99+' : pendingCount}
          </span>
        )}

        {/* Tooltip */}
        <div className="absolute top-full right-0 mt-2 w-44 bg-surface rounded-lg border border-black/5 shadow-xl p-3 opacity-0 group-hover:opacity-100 transition-opacity pointer-events-none z-[130]">
          <div className="flex items-center gap-1.5 mb-2">
            {online
              ? <Wifi size={11} className="text-emerald-500" />
              : <WifiOff size={11} className="text-muted-foreground" />}
            <p className="text-[10px] font-bold text-ink-secondary">
              {online ? 'Online' : 'Offline'}
            </p>
          </div>
          {pendingCount > 0 && (
            <p className="text-[10px] text-accent-signature font-semibold mb-1">
              {pendingCount} pending write{pendingCount !== 1 ? 's' : ''}
            </p>
          )}
          <div className="flex items-center justify-between pt-2 border-t border-black/5">
            <span className="text-[9px] text-muted-foreground">Last sync</span>
            <span className="text-[9px] font-bold text-ink-primary">{relTime}</span>
          </div>
        </div>
      </div>

      {/* Manual sync button */}
      <button
        onClick={syncNow}
        disabled={syncing}
        title="Sync now"
        className={`w-7 h-7 rounded-xl flex items-center justify-center border border-black/5 shadow-sm transition-all
          ${syncing
            ? 'bg-muted text-muted-foreground cursor-not-allowed'
            : 'bg-white text-muted-foreground hover:text-ink-primary hover:shadow-md active:scale-95'
          }`}
      >
        <RefreshCw size={12} className={syncing ? 'animate-spin' : ''} />
      </button>
    </div>
  );
}
