import { useState, useEffect, useCallback, useMemo, useRef } from 'react';
import { supabase } from '../../lib/supabase';
import { useTenant } from '../../context/TenantContext';
import { realtimeEnabled } from '../../lib/realtime';
import { usePageRead } from '../../hooks/usePageRead';
import { fetchAllPages } from '../../lib/fetchAllPages';
import { inPageOrder } from '../../lib/pageOrder';
import { useReadTogether } from './reportRefresh';
import { useShortRead, shortMessage, countRows, REPORT_CEILING } from './reportReads';

/**
 * useReportData - Custom hook for premium report data fetching with Database Sync (Realtime)
 * 
 * @param {Object} options 
 * @param {string} options.table - The Supabase table name
 * @param {string} options.select - The select string (inc. joins)
 * @param {Object} options.filters - Current filter state { dateRange, client, status, etc. }
 * @param {string} options.dateColumn - The column name for date filtering
 */
// Every table reports read from soft-deletes via deleted_at. The hook applies
// the filter automatically for these; without it, 19 of 21 operations reports
// were counting deleted rows (audited live: 5 deleted sales worth ₹6,240 and
// 7 deleted client payments were inflating revenue and client statements).
// Callers can still pass their own nullFilters; this is the safety net.
const SOFT_DELETE_TABLES = new Set([
  'sales', 'expenses', 'purchases', 'products', 'clients', 'suppliers',
  'client_payments', 'invoices', 'product_batches', 'sale_batch_consumption',
  'users', 'vehicles', 'routes', 'employees', 'payroll', 'sale_item_serials',
  'inventory_balances', 'movement_log', 'sales_returns', 'day_book',
]);

const useReportData = ({
  table,
  select = '*',
  filters = {},
  dateColumn = 'date',
  params = {}, // Additional static equality params
  nullFilters = {}, // Columns that must be NULL e.g. { deleted_at: null }
  skipTenantFilter = false, // Opt-out for global/admin reports
  // (rows) => a promise of a function: what a refresh must read for these rows and
  // show in the same swap.
  withRows = null,
  // false: there is nothing to ask for yet (no customer chosen). Nothing is read, and
  // `loading` stays true: no rows is not an answer.
  enabled = true,
}) => {
  const { currentTenantId } = useTenant();
  const ready = enabled && (skipTenantFilter || !!currentTenantId);
  const [data, setData] = useState([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState(null);
  const [short, setShort] = useState(null); // not every row could be read
  const [lastUpdated, setLastUpdated] = useState(null);

  // Ref to track if component is mounted to prevent state updates on unmount
  const isMounted = useRef(true);
  // Only the latest read is shown: an earlier, slower one must not land over it.
  const asked = useRef(0);

  // All the rows, or why they are not all there. Changes nothing on screen.
  const readRows = useCallback(async () => {
    const build = (options) => {
      let query = supabase.from(table).select(select, options);

      // Tenant scoping (defence-in-depth; RLS still enforces at DB level).
      if (!skipTenantFilter && currentTenantId) {
        query = query.eq('tenant_id', currentTenantId);
      }

      // 1. Date Range Filtering (Absolute Logic)
      if (filters.dateRange) {
        const { start, end } = filters.dateRange;
        if (start) query = query.gte(dateColumn, start);
        if (end) query = query.lte(dateColumn, end);
      }

      // 2. Dynamic Filtering Logic
      Object.entries(filters).forEach(([key, value]) => {
        if (key === 'dateRange' || value === undefined || value === null || value === 'ALL') return;
        query = query.eq(key, value);
      });

      // 3. Static Params Injection
      Object.entries(params).forEach(([key, value]) => {
        query = query.eq(key, value);
      });

      // 4. Null Filters (e.g. soft-delete: deleted_at IS NULL)
      Object.keys(nullFilters).forEach((key) => {
        query = query.is(key, null);
      });

      // 5. Automatic soft-delete exclusion for known tables (see
      // SOFT_DELETE_TABLES above). Skipped when the caller already filtered.
      if (SOFT_DELETE_TABLES.has(table) && !('deleted_at' in nullFilters)) {
        query = query.is('deleted_at', null);
      }
      return query;
    };

    // The server answers at most 1,000 rows a request, whatever is asked:
    // every report read goes a page at a time to the end.
    const res = await fetchAllPages(
      () => inPageOrder(build(), table),
      { label: table, ceiling: REPORT_CEILING },
    );
    if (res.error && !res.data.length) throw res.error;

    // Part of the rows is not an answer: none are handed to the report.
    const problem = res.complete ? null
      : shortMessage(table, res.data.length, await countRows(build));
    return { rows: problem ? [] : res.data, problem };
  }, [table, select, JSON.stringify(filters), dateColumn, JSON.stringify(params), JSON.stringify(nullFilters), currentTenantId, skipTenantFilter]);

  // After "Sync now", together with the report's other reads.
  const alone = useReadTogether(async () => {
    if (!ready) return null;
    const { rows, problem } = await readRows();
    if (problem) throw new Error(problem);
    const showMore = await withRows?.(rows);
    return () => {
      if (!isMounted.current) return;
      asked.current += 1; // a read still on its way is older than these rows
      setShort(null);
      setError(null);
      setData(rows);
      setLastUpdated(new Date().toISOString());
      setLoading(false);
      showMore?.();
    };
  }, !!error);

  const fetchData = useCallback(async (isSilent = false) => {
    const mine = ++asked.current;
    const current = () => isMounted.current && mine === asked.current;
    // Wait for tenant context to resolve before firing any query. Skipping
    // this guard lets the report briefly fetch across all tenants before
    // RLS kicks in — a defence-in-depth regression we avoid here.
    if (!ready) {
      if (isMounted.current && enabled) setLoading(false);
      return;
    }
    if (!isSilent) { setLoading(true); alone(); }
    if (isMounted.current) setError(null);

    try {
      const { rows, problem } = await readRows();
      if (current()) {
        setShort(problem);
        setError(problem);
        setData(rows);
        if (!problem) setLastUpdated(new Date().toISOString());
      }

    } catch (err) {
      console.error(`[Matrix-Sync] Error synchronizing ${table}:`, err);
      if (current()) {
        setShort(null);
        setError(err.message || 'Synchronization conflict. Please check terminal connection.');
      }
    } finally {
      if (current()) {
        setLoading(false);
      }
    }
  }, [readRows, alone, table, ready, enabled]);

  // Initial Fetch on Perspective Change
  useEffect(() => {
    isMounted.current = true;
    fetchData();

    return () => {
      isMounted.current = false;
    };
  }, [table, select, JSON.stringify(filters), JSON.stringify(params), JSON.stringify(nullFilters), currentTenantId, skipTenantFilter, enabled]);

  // --- DATABASE SYNC (Realtime) ---
  // Held in a ref so the subscription effect below does NOT depend on
  // fetchData. fetchData is rebuilt whenever filters change, so depending on
  // it tore the channel down and re-subscribed on every date-preset click.
  // Each re-subscribe makes Supabase Realtime re-evaluate its publication
  // tables — measured at 18k calls / 523s of database time on prod.
  const fetchDataRef = useRef(fetchData);
  useEffect(() => { fetchDataRef.current = fetchData; }, [fetchData]);

  useEffect(() => {
    if (!ready) return undefined;

    // Scoped to this tenant. Previously subscribed with no filter at all, so
    // every write by every tenant in the database was replicated to every
    // client and triggered a full refetch here.
    // Realtime policy: see src/lib/realtime.js
    if (!realtimeEnabled('reports')) return;
    const channel = supabase
      .channel(`report_${table}_${currentTenantId || 'global'}_${Math.random().toString(36).slice(2, 8)}`)
      .on(
        'postgres_changes',
        {
          event: '*',
          schema: 'public',
          table,
          ...(skipTenantFilter || !currentTenantId
            ? {}
            : { filter: `tenant_id=eq.${currentTenantId}` }),
        },
        () => {
          // Silent revalidation — no loader, no layout shift.
          if (!document.hidden) fetchDataRef.current?.(true);
        }
      )
      .subscribe();

    // No polling fallback. Realtime covers live changes, and the shared
    // useRefetchOnFocus hook already refreshes on tab focus. The old 60s
    // interval re-ran every mounted report's full query every minute for as
    // long as the page stayed open.
    return () => { supabase.removeChannel(channel); };
  }, [table, currentTenantId, skipTenantFilter, ready]);

  const retry = useCallback(() => fetchDataRef.current?.(), []);
  useShortRead(short, retry);

  // Refresh now in the web top bar, and its "Last updated" (lib/refreshNow).
  usePageRead(fetchData, { loading, error, enabled: ready });
  return {
    data,
    loading,
    error,
    lastUpdated,
    refetch: () => fetchData() // Explicit manual sync
  };
};

export default useReportData;
