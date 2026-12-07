import { useEffect, useState, useSyncExternalStore, useCallback, useMemo } from 'react';
import { readStore } from '../lib/readStore';
import { localFirstEnabled } from '../lib/offline/mode';

/**
 * The staleness contract, for screens.
 *
 *   savedCopy   the rows on screen are a saved copy the server has not
 *               confirmed yet (from this device, or read more than a minute
 *               ago and being re-checked)
 *   updating    that confirmation is in flight
 *   error       the read or the confirmation failed: the server's reason
 *   savedAt     when the oldest saved copy on screen was saved (ms), or null
 *   freshIds    ids that arrived in the last refresh (tinted for ~3 s)
 *   retry()     "Try again": a full read in the background
 *
 * Every data hook that reads through the shared store spreads this into what
 * it returns as `freshness`. Desktop (local-first) has its own cache path and
 * always reports a current copy here.
 */
const subscribe = (fn) => readStore.subscribe(fn);
const version = () => readStore.version;

export const NOT_TRACKED = Object.freeze({ savedCopy: false, updating: false, error: null, savedAt: null, freshIds: [], retry: () => {} });

export function useFreshness(tenantId, keys) {
  const v = useSyncExternalStore(subscribe, version, version);
  const keyStr = (keys || []).join('|');
  const retry = useCallback(() => readStore.retry(tenantId, keyStr ? keyStr.split('|') : []), [tenantId, keyStr]);
  return useMemo(() => {
    if (localFirstEnabled() || !tenantId) return NOT_TRACKED;
    return { ...readStore.freshness(tenantId, keyStr ? keyStr.split('|') : []), retry };
  // `v` is the store's version: re-derive when anything moved.
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [v, tenantId, keyStr, retry]);
}

/** The top-bar status over every list held for this shop (lib/tableStore status). */
export function useReadStatus() {
  const v = useSyncExternalStore(subscribe, version, version);
  // eslint-disable-next-line react-hooks/exhaustive-deps
  return useMemo(() => ({ ...readStore.status(), retry: () => readStore.retryAll() }), [v]);
}

/**
 * A stable identity for one mounted screen, so rows that land later reach it,
 * released when it unmounts.
 */
export function useReadOwner() {
  const [owner] = useState(() => ({}));
  useEffect(() => () => readStore.releaseOwner(owner), [owner]);
  return owner;
}

/**
 * What a hook does when the tab comes back: on the web, re-check its lists
 * through the shared store (one probe call for every screen and every list it
 * covers; a full read for the rest); on desktop, its old full refetch.
 */
export function focusRefresh(tenantId, keys, fallback) {
  if (localFirstEnabled() || !readStore.handles(tenantId, 'products')) return fallback?.();
  return readStore.refresh(tenantId, keys);
}
