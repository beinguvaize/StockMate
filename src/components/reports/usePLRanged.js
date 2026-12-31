import { useCallback, useEffect, useRef, useState } from 'react';
import { useReadTogether } from './reportRefresh';
import { usePageRead } from '../../hooks/usePageRead';
import { supabase } from '../../lib/supabase';
import { useTenant } from '../../context/TenantContext';

const readPl = (tenantId, from, to) => supabase
  .rpc('get_pl_ranged', { p_tenant_id: tenantId, p_from: from, p_to: to })
  .then(({ data, error }) => {
    if (error) throw error;
    return Array.isArray(data) ? data[0] : data;
  });

/**
 * Period P&L straight from get_pl_ranged — the same figures the books use.
 *
 * Reports must not recompute this in the client. The RPC nets returns off both
 * revenue and COGS (return cost priced from products.costPrice), applies the
 * tenant's tax_mode when splitting GST, and honours expenses.exclude_from_pl.
 * Reimplementing that here would be a second, drifting definition of profit —
 * which is how a report can quietly disagree with the books.
 *
 * Returns { pl, forKey, fetchedAt, loading, error, refetch }; `forKey` is the
 * `from|to` that `pl` and `error` answer (the last period's stay while the next
 * is read), `fetchedAt` when (ms).
 * pl is null until loaded, then:
 * { revenue_net, output_gst, cogs, returns_total, expenses, gross_profit, net_profit }
 */
export default function usePLRanged(from, to) {
  const { currentTenantId } = useTenant();
  const [pl, setPl] = useState(null);
  const [forKey, setForKey] = useState(null);
  const [fetchedAt, setFetchedAt] = useState(null);
  const [loading, setLoading] = useState(true);
  // Kept so a caller can say "could not load" instead of showing a zero.
  const [error, setError] = useState(null);
  const [nonce, setNonce] = useState(0);
  // refetch() resolves when the read it asked for has answered.
  const waiters = useRef([]);
  const settle = () => { const w = waiters.current; waiters.current = []; for (const fn of w) fn(); };

  // The latest answer wins: a read on its way when a refresh was shown is older.
  const turn = useRef(0);
  const show = (next) => {
    setPl(next);
    setForKey(`${from}|${to}`);
    setFetchedAt(Date.now());
    setError(null);
    setLoading(false);
    settle();
  };
  const alone = useReadTogether(async () => {
    if (!currentTenantId || !from || !to) return null;
    const next = await readPl(currentTenantId, from, to);
    return () => { turn.current += 1; show(next); };
  }, !!error);

  useEffect(() => {
    if (!currentTenantId || !from || !to) { settle(); return undefined; }
    let dead = false;
    const mine = ++turn.current;
    setLoading(true);
    alone();
    supabase
      .rpc('get_pl_ranged', { p_tenant_id: currentTenantId, p_from: from, p_to: to })
      .then(({ data, error }) => {
        if (dead || mine !== turn.current) return;
        // Surface the reason — a silent catch here would show an empty P&L
        // strip that looks like "no trade this period" rather than a failure.
        if (error) console.error('[usePLRanged] get_pl_ranged failed:', error.message, error);
        setPl(error ? null : (Array.isArray(data) ? data[0] : data));
        setForKey(`${from}|${to}`);
        setFetchedAt(Date.now());
        setError(error ? (error.message || 'Read failed') : null);
        setLoading(false);
        settle();
      }, (err) => {
        if (dead || mine !== turn.current) return;
        console.error('[usePLRanged] get_pl_ranged threw:', err?.message || err, err);
        setPl(null);
        setForKey(`${from}|${to}`);
        setError(err?.message || 'Read failed');
        setLoading(false);
        settle();
      });
    return () => { dead = true; };
  }, [currentTenantId, from, to, nonce, alone]);

  const refetch = useCallback(() => new Promise((res) => { waiters.current.push(res); setNonce(n => n + 1); }), []);
  // Refresh now in the web top bar, and its "Last updated" (lib/refreshNow).
  usePageRead(refetch, { loading, error, enabled: !!currentTenantId && !!from && !!to });
  return { pl, forKey, fetchedAt, loading, error, refetch };
}
