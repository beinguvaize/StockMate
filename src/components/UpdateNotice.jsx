/**
 * "A new version is ready" -- the web app's notice that this page still runs
 * an older build than the one now on the server (lib/swUpdate.js decides).
 *
 * It never reloads by itself. Reload goes through swUpdater.requestReload():
 *   - a save or a sync running  -> "Saving… try again in a moment." (nothing done)
 *   - unsaved work on screen    -> asks first, in plain words
 *   - otherwise                 -> reloads
 * Waiting offline sales are kept on this device (IndexedDB outbox), so a
 * reload does not lose them; a sync in progress is waited for (above).
 *
 * Sits in the page flow at the top of the screen, like the trial and billing
 * banners (AppLayout MainContent), so it never covers a Save or Pay button.
 * Close hides it until the next screen change. Never shown in the desktop app
 * (no service worker there; electron-updater has its own notice).
 */
import React, { useEffect, useState, useSyncExternalStore } from 'react';
import { RefreshCw, X } from 'lucide-react';
import { swUpdater } from '../lib/swUpdateInstance';
import { isElectron } from '../lib/offline/mode';

export const UPDATE_WORDS = {
  ready: 'A new version is ready.',
  unsaved: 'You have unsaved work on this screen. Reload anyway?',
  saving: 'Saving… try again in a moment.',
};

export const SAVING_NOTE_MS = 4_000;

const BTN = 'text-[12px] font-bold bg-white/15 hover:bg-white/25 rounded-pill px-3.5 py-1.5 transition-colors whitespace-nowrap';

/** The look only: mode is 'ready' | 'unsaved' | 'saving'. */
export function UpdateNoticeView({ mode = 'ready', onReload, onConfirm, onKeep, onDismiss }) {
  return (
    <div role="status" data-testid="update-notice"
      className="bg-ink-primary text-white rounded-xl px-4 py-2.5 mb-4 flex items-center justify-between gap-3 flex-wrap no-print">
      <span className="flex items-center gap-2 text-[13px] font-semibold">
        <RefreshCw size={15} className="flex-shrink-0" aria-hidden="true" />
        {UPDATE_WORDS[mode] || UPDATE_WORDS.ready}
      </span>
      <div className="flex items-center gap-1.5">
        {mode === 'unsaved' ? (
          <>
            <button type="button" onClick={onConfirm} className={BTN}>Reload anyway</button>
            <button type="button" onClick={onKeep} className={BTN}>Keep working</button>
          </>
        ) : (
          <>
            <button type="button" onClick={onReload} className={BTN}>Reload</button>
            <button type="button" onClick={onDismiss} aria-label="Close"
              className="grid h-7 w-7 place-items-center rounded-xl text-white/70 hover:bg-white/15 hover:text-white transition-colors">
              <X size={14} />
            </button>
          </>
        )}
      </div>
    </div>
  );
}

export default function UpdateNotice() {
  const st = useSyncExternalStore(swUpdater.subscribe, swUpdater.getState, swUpdater.getState);
  const [mode, setMode] = useState('ready');

  // "Saving…" is a passing note: back to plain Reload after a moment.
  useEffect(() => {
    if (mode !== 'saving') return undefined;
    const t = setTimeout(() => setMode('ready'), SAVING_NOTE_MS);
    return () => clearTimeout(t);
  }, [mode]);

  if (isElectron() || !st.stale || st.dismissed) return null;

  const tryReload = (confirmed) => {
    const r = swUpdater.requestReload({ confirmed });
    if (r === 'saving') setMode('saving');
    else if (r === 'unsaved') setMode('unsaved');
  };

  return (
    <UpdateNoticeView
      mode={mode}
      onReload={() => tryReload(false)}
      onConfirm={() => tryReload(true)}
      onKeep={() => setMode('ready')}
      onDismiss={() => { setMode('ready'); swUpdater.dismiss(); }}
    />
  );
}
