/**
 * context/OfflineContext.jsx
 * Provides offline/sync state to the React tree via OfflineProvider + useOffline hook.
 *
 * Exposes: { online, syncing, lastSyncAt, pendingCount, syncNow }
 *
 * All effects are defensive — errors are caught and logged, never propagated.
 */

import React, {
  createContext,
  useContext,
  useEffect,
  useState,
  useCallback,
  useRef,
  useSyncExternalStore,
} from 'react';
import {
  startSync,
  stopSync,
  syncNow as engineSyncNow,
  getSyncing,
  AUTO_SYNC_INTERVAL_MS,
} from '../lib/offline/syncEngine.js';
import { probeConnectivity, CONNECTIVITY_CHECK_EVENT } from '../lib/supabase.js';
import { createConnectivityMonitor } from '../lib/connectivityMonitor.js';
import { pendingCount as outboxPendingCount, outboxSummary } from '../lib/offline/outbox.js';
import { persistStorage } from '../lib/offline/db.js';
import { isElectron } from '../lib/offline/hookAdapter.js';
import { localFirstEnabled, onLocalFirstChange } from '../lib/offline/mode.js';
import { sendingSoon } from '../lib/offline/syncLabels.js';

const AUTO_SYNC_LS_KEY = 'ledgr.autoSync';

// ─── Context ─────────────────────────────────────────────────────────────────

const OfflineContext = createContext({
  online: true,
  syncing: false,
  lastSyncAt: null,
  pendingCount: 0,
  failedCount: 0,
  failedBills: 0,
  pendingBills: 0,
  sendingSoonCount: 0,
  keptOtherShop: 0,
  storagePersisted: null,
  syncNow: async () => {},
  onSyncNowDone: () => () => {},
  autoSync: false,
  setAutoSync: () => {},
  autoSyncIntervalMs: AUTO_SYNC_INTERVAL_MS,
});

export function useOffline() {
  return useContext(OfflineContext);
}

// ─── Provider ─────────────────────────────────────────────────────────────────

export function OfflineProvider({ children }) {
  const [online, setOnline] = useState(
    typeof navigator !== 'undefined' ? navigator.onLine : true
  );
  const [syncing, setSyncing] = useState(false);
  const [lastSyncAt, setLastSyncAt] = useState(null);
  const [pendingCount, setPendingCount] = useState(0);
  // Ops the server has refused MAX attempts in a row (status FAILED). They
  // stay in the outbox and will not go through on their own, so the sync
  // button shows them until they are dealt with in Sync Diagnostics.
  const [failedCount, setFailedCount] = useState(0);
  const [failedBills, setFailedBills] = useState(0);
  // This shop's bills still waiting to go (refused ones left out).
  const [pendingBills, setPendingBills] = useState(0);
  // Of the waiting ones, those queued a moment ago, and when that is over.
  const [sendingSoonCount, setSendingSoonCount] = useState(0);
  const [sendingSoonUntil, setSendingSoonUntil] = useState(0);
  const [keptOtherShop, setKeptOtherShop] = useState(0);
  // navigator.storage.persist() result: true / false, null = not asked.
  const [storagePersisted, setStoragePersisted] = useState(null);

  // Does this install, for the shop signed in NOW, keep bills on the device?
  // Read from mode.js and re-read when it flips. It flips when the tenant
  // resolves (TenantProvider), which on the web happens after this provider
  // has mounted: asking once at mount got the "no tenant" answer, so a web
  // shop in the rollout never started the sync engine and a bill saved
  // offline was never sent. Desktop: true from the first render, never flips.
  const localFirstOn = useSyncExternalStore(onLocalFirstChange, localFirstEnabled, localFirstEnabled);

  // Auto-sync preference persisted in localStorage. An install that keeps
  // bills on the device (desktop, or a web shop in the rollout) defaults ON
  // (every 10 min); an ordinary web shop defaults OFF. A saved user choice
  // always wins. null = no saved choice.
  const [savedAutoSync, setSavedAutoSync] = useState(() => {
    try {
      const saved = localStorage.getItem(AUTO_SYNC_LS_KEY);
      if (saved === '1') return true;
      if (saved === '0') return false;
      return null;
    } catch (_) { return false; }
  });
  const autoSync = savedAutoSync ?? (isElectron() || localFirstOn);
  const setAutoSync = useCallback((v) => {
    setSavedAutoSync(!!v);
    try { localStorage.setItem(AUTO_SYNC_LS_KEY, v ? '1' : '0'); } catch (_) {}
  }, []);

  // Ref to avoid stale closures in the syncNow callback
  const syncingRef = useRef(false);

  // ── Connectivity tracking (probe-based) ──
  // navigator.onLine alone is unreliable — it false-negatives on transient
  // blips and can stick "offline" while the network is fine, which scared
  // users into thinking saves were blocked. Instead, treat the browser
  // online/offline events as triggers and confirm with a real reachability
  // probe. Require two consecutive probe failures before showing offline so
  // a single hiccup doesn't flip the badge; recover immediately on success.
  //
  // WHEN to probe lives in lib/connectivityMonitor.js: on focus, on network
  // events, after a failed request, every 30 s while offline, every 5 min
  // while in use, never while the tab is hidden. It was every 25 s, always.
  useEffect(() => {
    const monitor = createConnectivityMonitor({
      probe: () => probeConnectivity(),
      onChange: (isOnline) => setOnline(isOnline),
      checkEvent: CONNECTIVITY_CHECK_EVENT,
    });
    monitor.start();
    return () => monitor.stop();
  }, []);

  // ── Refresh pending count helper ──
  const refreshPendingCount = useCallback(async () => {
    try {
      const sum = await outboxSummary();
      // This shop's own ops: the ones Sync Now will send. Another shop's kept
      // ops are counted apart and never sent under this login.
      setPendingCount(sum.mine);
      setFailedCount(sum.mineFailed);
      setFailedBills(sum.mineFailedBills);
      setPendingBills(Math.max(0, (sum.mineBills || 0) - (sum.mineFailedBills || 0)));
      setKeptOtherShop(sum.otherShop);
      const soon = sendingSoon(sum.mineRows, { desktop: isElectron() });
      setSendingSoonCount(soon.count);
      setSendingSoonUntil(soon.until);
    } catch (err) {
      // Summary needs the database; fall back to the plain count.
      console.error('[OfflineContext] outbox summary failed:', err);
      setSendingSoonCount(0);
      try { setPendingCount(await outboxPendingCount()); } catch (_) { /* logged above */ }
    }
  }, []);

  // A row that should have gone by now is counted as waiting from then on.
  useEffect(() => {
    if (!sendingSoonUntil) return undefined;
    const t = setTimeout(refreshPendingCount, Math.max(0, sendingSoonUntil - Date.now()));
    return () => clearTimeout(t);
  }, [refreshPendingCount, sendingSoonUntil]);

  // ── Sync completion callback passed to startSync ──
  const onSyncComplete = useCallback(
    (isoTs) => {
      try {
        setLastSyncAt(isoTs);
        setSyncing(false);
        syncingRef.current = false;
        refreshPendingCount();
      } catch (err) {
        console.error('[OfflineContext] onSyncComplete error:', err);
      }
    },
    [refreshPendingCount]
  );

  // ── Poll getSyncing() to track in-progress state ──
  useEffect(() => {
    const poll = setInterval(() => {
      try {
        const current = getSyncing();
        if (current !== syncingRef.current) {
          syncingRef.current = current;
          setSyncing(current);
        }
      } catch (_) {}
    }, 500);
    return () => clearInterval(poll);
  }, []);

  // ── Start / stop the sync engine — wherever this install bills locally ──
  // Restarts whenever the autoSync toggle changes so the new interval
  // (or its absence) takes effect immediately.
  //
  // This used to re-sniff the user agent inline, which made it a THIRD copy of
  // "is this desktop" with its own slightly different rule (no window.electron
  // check). It now asks the same gate as the hooks: a web tenant in the rollout
  // gets the engine, a tenant outside it gets exactly what it had before.
  // Ask once, at startup, for storage the browser will not evict: the outbox
  // holds bills that exist nowhere else yet. The answer is shown on Sync
  // Diagnostics. Counts are refreshed on a timer so a bill queued (or failed)
  // between syncs shows on the button without waiting for the next sync.
  //
  // Both effects key on localFirstOn, so they start when the tenant resolves
  // into the rollout, stop when a shop switch takes it out, and start again
  // when one brings it back. On desktop it is true throughout: they start once
  // at mount, exactly as before.
  useEffect(() => {
    if (!localFirstOn) return undefined;
    let cancelled = false;
    persistStorage().then((ok) => { if (!cancelled) setStoragePersisted(!!ok); });
    refreshPendingCount();
    const iv = setInterval(refreshPendingCount, 10000);
    // A row queued, tried or removed, in this tab or another, is counted at once
    // (outbox.js tellChanged). Without BroadcastChannel the timer still does it.
    let changes = null;
    try {
      changes = new BroadcastChannel('stockmate-outbox');
      changes.onmessage = () => { refreshPendingCount(); };
    } catch (err) {
      console.warn('[OfflineContext] waiting count follows the timer only:', err?.message || err);
    }
    return () => { cancelled = true; clearInterval(iv); changes?.close(); };
  }, [refreshPendingCount, localFirstOn]);

  useEffect(() => {
    if (!localFirstOn) return undefined;

    try {
      startSync(onSyncComplete, { intervalMs: autoSync ? AUTO_SYNC_INTERVAL_MS : 0 });
    } catch (err) {
      console.error('[OfflineContext] startSync error:', err);
    }
    return () => {
      try { stopSync(); }
      catch (err) { console.error('[OfflineContext] stopSync error:', err); }
    };
  }, [onSyncComplete, autoSync, localFirstOn]);

  // ── "Sync now" finished: screens that show figures re-read them ──
  // Only a manual Sync now that completed tells anyone; the auto-sync timer
  // does not, so no page reads more than it did before. The desktop
  // Dashboard subscribes (its own refresh button is gone on desktop).
  const syncNowListeners = useRef(new Set());
  const onSyncNowDone = useCallback((fn) => {
    syncNowListeners.current.add(fn);
    return () => { syncNowListeners.current.delete(fn); };
  }, []);

  // ── Manual syncNow exposed to consumers ──
  // Resolves to the sync's timestamp, or null when the cycle did not finish
  // (the engine has already logged why).
  const syncNow = useCallback(async () => {
    let ts = null;
    try {
      setSyncing(true);
      ts = await engineSyncNow();
      if (ts) {
        setLastSyncAt(ts);
        await refreshPendingCount();
      }
    } catch (err) {
      console.error('[OfflineContext] manual syncNow error:', err);
    } finally {
      setSyncing(false);
    }
    if (ts) {
      for (const fn of [...syncNowListeners.current]) {
        try { fn(ts); } catch (err) { console.error('[OfflineContext] a sync-now listener failed:', err); }
      }
    }
    return ts;
  }, [refreshPendingCount]);

  const value = {
    online,
    syncing,
    lastSyncAt,
    pendingCount,
    failedCount,
    failedBills,
    pendingBills,
    sendingSoonCount,
    keptOtherShop,
    storagePersisted,
    refreshPendingCount,
    syncNow,
    onSyncNowDone,
    autoSync,
    setAutoSync,
    autoSyncIntervalMs: AUTO_SYNC_INTERVAL_MS,
  };

  return <OfflineContext.Provider value={value}>{children}</OfflineContext.Provider>;
}
