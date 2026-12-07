import { useCallback, useEffect, useState } from 'react';
import { expirySnapshot, fetchExpiryAtRisk, subscribeExpiry } from '../lib/expiryAtRisk';

// An answer younger than this is shown as it is when another reader mounts
// (the card opening while the bell read moments ago); older, it is read again.
const FRESH_MS = 30_000;

/**
 * { data: { total, expired, soon, value } | null, error, loading, refetch }.
 * The bell and the Dashboard's expiry card both call this, so they share one
 * read and one answer (lib/expiryAtRisk).
 */
export function useExpiryAtRisk(tenantId, { enabled = true } = {}) {
  const on = !!tenantId && enabled;
  const [, setTick] = useState(0);

  useEffect(() => {
    if (!on) return undefined;
    const off = subscribeExpiry(tenantId, () => setTick((n) => n + 1));
    const s = expirySnapshot(tenantId);
    const stale = !s.fetchedAt || Date.now() - s.fetchedAt.getTime() > FRESH_MS;
    if (stale && !s.loading) fetchExpiryAtRisk(tenantId);
    return off;
  }, [on, tenantId]);

  const refetch = useCallback(() => (on ? fetchExpiryAtRisk(tenantId) : Promise.resolve(null)), [on, tenantId]);
  const snap = on ? expirySnapshot(tenantId) : { data: null, error: null, loading: false, fetchedAt: null };
  return { ...snap, refetch };
}

export default useExpiryAtRisk;
