/**
 * useOfflineGrace - desktop only. While offline, reports how long the machine
 * has been offline and how many grace days are left. Returns null otherwise.
 */
import { useEffect, useState } from 'react';
import { useOffline } from '../../context/OfflineContext.jsx';
import { isElectron, loadBootstrap, graceInfo, touchMaxSeen } from './authGuard.js';

/** Days left at which offline becomes a deadline worth warning about. */
export const GRACE_WARN_DAYS = 7;

/** The grace info when the deadline is near (banner + top bar), else null. */
export function graceNearlyUp(g) {
  return g && g.daysLeft <= GRACE_WARN_DAYS ? g : null;
}

export function useOfflineGrace() {
  const { online, pendingCount } = useOffline();
  const [info, setInfo] = useState(null);

  useEffect(() => {
    if (online || !isElectron()) { setInfo(null); return undefined; }
    let alive = true;
    const run = async () => {
      try {
        const b = await loadBootstrap();
        if (!alive || !b?.validatedAt) return;
        const now = Date.now();
        // Hourly: record the latest time seen, and judge the window (and a
        // clock moved back) against it, as the launch check does.
        const maxSeen = await touchMaxSeen(now);
        if (!alive) return;
        setInfo({
          ...graceInfo(b, now, maxSeen),
          daysOffline: Math.max(0, Math.floor((now - b.validatedAt) / 86400000)),
        });
      } catch (err) {
        console.warn('[useOfflineGrace] could not read bootstrap:', err);
      }
    };
    run();
    const id = setInterval(run, 60 * 60 * 1000);
    return () => { alive = false; clearInterval(id); };
  }, [online]);

  return info ? { ...info, pendingCount: pendingCount || 0 } : null;
}
