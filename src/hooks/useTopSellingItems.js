import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { supabase } from '../lib/supabase';
import { fetchIdsThenRows } from '../lib/fetchIdsThenRows';
import { hydrateSales } from '../lib/saleLines';
import { rankTopSelling } from '../lib/topSelling';
import { usePageRead } from './usePageRead';

// Only what the ranking reads: the void flags and the lines (from the
// sale_items table, with the blob as the fallback hydrateSale already uses).
const SELECT = 'id, date, status, "paymentStatus", voided_at, items, '
  + 'sale_items(line_no, product_id, product_name, quantity, rate)';

/**
 * The read itself (exported for its test). Ids in date order first, then the
 * rows (blob + nested lines) by id with no ORDER BY: sorting the wide rows
 * themselves spilled to disk on a small database (lib/fetchIdsThenRows.js).
 */
export const TOP_SELLING_SMALL = 250;

// `date desc` as Postgres orders it: NULLs first.
const byDateDesc = (a, b) => {
  const x = a?.date ?? null; const y = b?.date ?? null;
  if (x === y) return 0;
  if (x == null) return -1;
  if (y == null) return 1;
  return x < y ? 1 : -1;
};

export function readTopSellingSales(client, tenantId, { start = null, end = null } = {}) {
  const filtered = (select) => {
    let q = client.from('sales').select(select)
      .eq('tenant_id', tenantId).is('deleted_at', null);
    if (start) q = q.gte('date', start);
    if (end) q = q.lte('date', end);
    return q;
  };
  return fetchIdsThenRows({
    // A day or a week is usually a few hundred bills at most: one request.
    small: { limit: TOP_SELLING_SMALL, read: (n) => filtered(SELECT).limit(n), compare: byDateDesc },
    listIds: () => filtered('id').order('date', { ascending: false }),
    readRows: (ids) => client.from('sales').select(SELECT)
      .eq('tenant_id', tenantId).is('deleted_at', null).in('id', ids),
    label: 'sales (top selling)',
  });
}

/**
 * The period's sales lines, for the top-selling ranking (lib/topSelling.js).
 * Read-only. `range` is { start, end } business dates, or null for all time.
 *
 * Returns { sales, loading, error, refetch }. A failed read keeps `error` so
 * the card says it could not load, rather than "No items sold".
 */
export default function useTopSellingSales(tenantId, range) {
  const [sales, setSales] = useState([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState(null);
  const seq = useRef(0);
  const start = range?.start || null;
  const end = range?.end || null;

  const load = useCallback(async () => {
    if (!tenantId) return;
    const mine = ++seq.current;
    setLoading(true);
    const res = await readTopSellingSales(supabase, tenantId, { start, end })
      .catch(err => ({ data: [], error: err }));
    if (mine !== seq.current) return;   // a newer period was asked for
    if (res.error) {
      console.error('[topSelling] sales read failed:', res.error?.message || res.error, res.error);
      setError(res.error?.message || 'Read failed');
    } else {
      setError(null);
      setSales(hydrateSales(res.data || []));
    }
    setLoading(false);
  }, [tenantId, start, end]);

  useEffect(() => { load(); }, [load]);
  // Refresh now in the web top bar, and its "Last updated" (lib/refreshNow).
  usePageRead(load, { loading, error, enabled: !!tenantId });
  return { sales, loading, error, refetch: load };
}

/** The ranking for a period, ready to draw. */
export function useTopSellingItems(tenantId, range, opts) {
  const q = useTopSellingSales(tenantId, range);
  const by = opts?.by, limit = opts?.limit;
  const ranked = useMemo(() => rankTopSelling(q.error ? [] : q.sales, { by, limit }), [q.sales, q.error, by, limit]);
  return { ...q, ...ranked };
}
