import { useState, useEffect, useCallback, useRef } from 'react';
import { supabase } from '../../lib/supabase';
import { useTenant } from '../../context/TenantContext';
import { useReadTogether } from './reportRefresh';
import { fetchAllPages } from '../../lib/fetchAllPages';

/** The day after a YYYY-MM-DD day (for a half-open [start, end + 1) window). */
export const nextDay = (day) => {
  const d = new Date(`${String(day).slice(0, 10)}T00:00:00Z`);
  d.setUTCDate(d.getUTCDate() + 1);
  return d.toISOString().slice(0, 10);
};

const SP_COLS = 'id, tenant_id, amount, date, created_at, deleted_at, payment_method, supplier_name, purchase_id';
const CP_COLS = 'id, tenant_id, amount, date, created_at, deleted_at';
const RF_COLS = 'id, tenant_id, client_id, amount, method, date, created_at, deleted_at';

/**
 * Every live supplier payment and client payment the server's GL dates inside
 * the window (see lib/glPaymentLines for the dates). Read a page at a time to
 * the end; a failed or cut-short read THROWS -- the report shows the error
 * rather than a ledger that is quietly missing payments.
 *
 *   supplier_payments.date is a NOT NULL date: date in [start, end].
 *   client_payments.date is text and may be empty: the GL dates those by
 *   created_at, so they are read by created_at in the window as well.
 *
 * @param from     (table) => a fresh supabase query builder for that table
 * @param range    { start, end } YYYY-MM-DD (either may be missing = open)
 * @returns { supplierPayments, clientPayments, clientRefunds }
 */
export async function readGlPayments(from, tenantId, range = {}) {
  const { start, end } = range || {};
  const endEx = end ? nextDay(end) : null;
  const win = (q, col, exclusiveEnd) => {
    let out = q;
    if (start) out = out.gte(col, start);
    if (end) out = exclusiveEnd ? out.lt(col, endEx) : out.lte(col, end);
    return out;
  };
  const base = (table, cols) => from(table).select(cols)
    .eq('tenant_id', tenantId).is('deleted_at', null).order('id', { ascending: true });

  const reads = [
    ['supplier payments', () => win(base('supplier_payments', SP_COLS), 'date', false)],
    // text dates: '2026-11-30T10:00' is after '2026-11-30', so the end is exclusive
    ['client payments', () => win(base('client_payments', CP_COLS).not('date', 'is', null).neq('date', ''), 'date', true)],
    ['client payments with no date', () => win(base('client_payments', CP_COLS).or('date.is.null,date.eq.'), 'created_at', true)],
    // Refunds (20270186): a date column, always set by the server.
    ['refunds', () => win(base('client_refunds', RF_COLS), 'date', false)],
  ];
  const results = [];
  for (const [label, q] of reads) {
    const res = await fetchAllPages(q, { label });
    if (res.error) throw res.error;
    if (!res.complete) {
      throw new Error(`The ${label} for this period are more than this report can read at once. Narrow the date range.`);
    }
    results.push((res.data || []).filter((r) => r && r.tenant_id === tenantId && !r.deleted_at));
  }
  const seen = new Set();
  const clientPayments = [...results[1], ...results[2]].filter((r) => {
    const k = String(r.id);
    if (seen.has(k)) return false;
    seen.add(k);
    return true;
  });
  return { supplierPayments: results[0], clientPayments, clientRefunds: results[3] || [] };
}

/** React hook around readGlPayments for the report's date window. */
export default function useGlPayments(range) {
  const { currentTenantId } = useTenant();
  const [data, setData] = useState({ supplierPayments: [], clientPayments: [], clientRefunds: [] });
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState(null);
  const mounted = useRef(true);
  const start = range?.start || null;
  const end = range?.end || null;

  // The latest answer wins: a read on its way when a refresh was shown is older.
  const turn = useRef(0);
  const alone = useReadTogether(async () => {
    if (!currentTenantId) return null;
    const next = await readGlPayments((t) => supabase.from(t), currentTenantId, { start, end });
    return () => { turn.current += 1; setData(next); setError(null); setLoading(false); };
  }, !!error);

  const run = useCallback(async () => {
    if (!currentTenantId) return;
    const mine = ++turn.current;
    const current = () => mounted.current && mine === turn.current;
    setLoading(true);
    alone();
    setError(null);
    try {
      const out = await readGlPayments((t) => supabase.from(t), currentTenantId, { start, end });
      if (current()) setData(out);
    } catch (err) {
      console.error('[useGlPayments] payments for the general ledger failed to load:', err);
      if (current()) {
        setData({ supplierPayments: [], clientPayments: [], clientRefunds: [] });
        setError(err);
      }
    } finally {
      if (current()) setLoading(false);
    }
  }, [currentTenantId, start, end, alone]);

  useEffect(() => {
    mounted.current = true;
    run();
    return () => { mounted.current = false; };
  }, [run]);

  return { ...data, loading, error, refetch: run };
}
