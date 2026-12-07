import { useCallback, useMemo } from 'react';
import { useDashboardKpis } from './useDashboardKpis';
import { useExpiryAtRisk } from './useExpiryAtRisk';
import useRefetchOnFocus from './useRefetchOnFocus';
import { deriveNotifications } from '../lib/shellNotifications';
import { formatCurrency } from '../lib/utils';

/**
 * The bell's lines (lib/shellNotifications) and the reads behind them.
 *
 *   - get_dashboard_kpis, shared with the Dashboard (useDashboardKpis)
 *   - the at-risk batches read SHARED with the Dashboard expiry alert
 *     (lib/expiryAtRisk, useExpiryAtRisk): this shop's batches with stock
 *     left and an expiry date on or before 30 days from now; "expired" is
 *     the part dated before today. One read serves both, so the bell and
 *     the card count the same rows.
 *
 * Read again when the tab comes back after a while and when the panel is
 * opened (`refresh`). Errors are kept, never turned into "nothing".
 */
export function useShellNotifications({ tenantId, gates, basePath = '' }) {
  const kpis = useDashboardKpis(tenantId, { enabled: !!gates?.kpis });
  const wantExpiry = !!tenantId && !!gates?.notify?.expiry;
  // Shared with the Dashboard's expiry card (lib/expiryAtRisk): one read of
  // the at-risk batches answers both, so their counts cannot differ.
  const exp = useExpiryAtRisk(tenantId, { enabled: wantExpiry });
  const expiry = useMemo(() => ({
    data: exp.data ? { expired: exp.data.expired, soon: exp.data.soon } : null,
    error: exp.error,
    at: exp.fetchedAt,
  }), [exp.data, exp.error, exp.fetchedAt]);
  const loadExpiry = exp.refetch;

  const { refetch: refetchKpis } = kpis;
  const refresh = useCallback(() => { refetchKpis(); loadExpiry(); }, [refetchKpis, loadExpiry]);
  useRefetchOnFocus(refresh, 30_000);

  const list = useMemo(() => deriveNotifications({
    kpi: kpis.data,
    expiry: expiry.data,
    gates: gates?.notify || {},
    basePath,
    money: (n) => formatCurrency(Math.round(n)).replace(/\.00$/, ''),
  }), [kpis.data, expiry.data, gates, basePath]);

  // A source that failed and has no earlier answer: its lines are unknown.
  const failed = [
    gates?.kpis && kpis.error && !kpis.data ? 'shop figures' : null,
    wantExpiry && expiry.error && !expiry.data ? 'expiring stock' : null,
  ].filter(Boolean);
  const loading = (gates?.kpis && kpis.loading && !kpis.data) || (wantExpiry && !expiry.data && !expiry.error);

  const times = [expiry.at, kpis.fetchedAt].filter(Boolean).map(d => d.getTime());
  const checkedAt = times.length ? new Date(Math.max(...times)) : null;

  return { list, failed, loading, refresh, checkedAt };
}

export default useShellNotifications;
