import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useOffline } from '../../context/OfflineContext';
import { ReportRefresh } from './reportRefresh';

const FRESH = { at: 'fresh', mixed: false, why: null };

/**
 * Wraps a report. When the button "Sync now" has finished (never after the
 * automatic sync) every read of the report is made again and shown in one swap.
 * Until then the old figures stay, complete, to print and export; when a read
 * fails they stay too, with a plain word that they are from before.
 *
 * `mixed`: another period was chosen meanwhile, so some rows on the page are newer
 * than others. Then nothing is shown until everything has been read.
 */
export default function RefreshTogether({ children }) {
  const { onSyncNowDone } = useOffline();
  const [state, setState] = useState(FRESH);
  const [failed, setFailedKeys] = useState([]);
  const now = useRef(FRESH);
  const readers = useRef(new Map());
  const turn = useRef(0);

  const readAll = useCallback(async (mixed = false) => {
    const mine = ++turn.current;
    const go = (next) => { now.current = next; setState(next); };
    go({ at: 'reading', mixed: mixed || now.current.mixed, why: null });
    // Reads that start in the same moment (a new period starts them all) ask once.
    await null;
    if (mine !== turn.current) return;
    try {
      const answers = await Promise.all([...readers.current.values()].map((read) => read()));
      if (mine !== turn.current) return;
      answers.forEach((show) => show?.());
      go(FRESH);
    } catch (err) {
      if (mine !== turn.current) return;
      console.error('[reports] the refresh after Sync now failed:', err?.message || err, err);
      go({ at: 'failed', mixed: now.current.mixed, why: err?.message || 'Read failed' });
    }
  }, []);

  useEffect(() => onSyncNowDone?.(() => { readAll(); }), [onSyncNowDone, readAll]);
  useEffect(() => () => { turn.current += 1; }, []);

  const group = useMemo(() => ({
    join: (key, read) => { readers.current.set(key, read); return () => { readers.current.delete(key); }; },
    alone: () => { if (now.current.at !== 'fresh') readAll(true); },
    setFailed: (key, on) => setFailedKeys((keys) => (on ? [...keys, key] : keys.filter((k) => k !== key))),
  }), [readAll]);

  const { at, mixed, why } = state;
  return (
    <ReportRefresh.Provider value={group}>
      {at === 'reading' && (
        <p role="status" className="no-print mb-2 text-[12.5px] text-mute">
          {mixed ? 'Reading the latest figures…' : 'Refreshing… the figures below are from before.'}
        </p>
      )}
      {at === 'failed' && (mixed || !failed.length) && (
        <div role="alert" className="no-print my-4 rounded-card border border-line bg-tile p-4 text-[13px] text-ink">
          <p className="font-semibold">The refresh failed: {why}</p>
          <p className="mt-1 text-ink-2">
            {mixed ? 'Nothing is shown, because some of the figures would be older than others.' : 'The figures below are from before it.'}
          </p>
          <button type="button" className="mt-3 font-semibold underline" onClick={() => readAll()}>Retry</button>
        </div>
      )}
      <div hidden={mixed}>{children}</div>
    </ReportRefresh.Provider>
  );
}
