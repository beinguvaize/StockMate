import { useState, useEffect, useCallback, useRef } from 'react';
import { supabase } from '../../lib/supabase';
import { useTenant } from '../../context/TenantContext';
import { useReadTogether } from './reportRefresh';
import { fetchAllPages } from '../../lib/fetchAllPages';
import { nextDay } from './useGlPayments';

const SALE_COLS = 'id, tenant_id, date, totalAmount, totalCogs, paidAmount, paymentMethod, paymentStatus, status, voided_at, deleted_at, '
  + 'sale_items(line_total, tax_rate, deleted_at)';
const RECEIPT_COLS = 'id, tenant_id, date, direction, amount, ref_type, ref_id';
const RETURN_COLS = 'id, tenant_id, date, total_amount, client_id, sale_id, '
  + 'sales_return_items(line_total, tax_rate, quantity, cost_price, deleted_at), '
  // The bill's void state: a voided bill's return has no journal (20270167).
  + 'sale:sales(voided_at, status, paymentStatus)';

/** How many sale ids go in one `ref_id in (...)` request (keeps the URL short). */
export const ID_CHUNK = 100;

const tooMany = (label) => new Error(
  `The ${label} for this period are more than this report can read at once. Narrow the date range.`,
);

async function readAll(q, label, tenantId) {
  const res = await fetchAllPages(q, { label });
  if (res.error) throw res.error;
  if (!res.complete) throw tooMany(label);
  return (res.data || []).filter((r) => r && r.tenant_id === tenantId);
}

/**
 * Everything the General Ledger report needs to show the server's sale,
 * sale-receipt and sales-return journals for the window (lib/glSaleLines).
 * Read a page at a time to the end; a failed or cut-short read THROWS -- the
 * report shows the error rather than a ledger quietly missing sales.
 *
 *   sales            live rows, date (text) in [start, end + 1), with their
 *                    sale_items for the GST split
 *   receipts         cash-ledger SALE rows, date in [start, end + 1)
 *   ledgerSaleIds    ids of the window's sales that have a SALE ledger row on
 *                    ANY date (the server's inferred receipt is only for a
 *                    sale with none)
 *   returns          sales_returns, date in the window, with their lines.
 *                    Not filtered on deleted_at: gl_post_sales_returns keeps a
 *                    journal for a soft-deleted return (production has none).
 *   taxMode          business_profile.tax_mode (null when unset = EXCLUSIVE)
 *
 * @param from  (table) => a fresh supabase query builder for that table
 */
export async function readGlSales(from, tenantId, range = {}) {
  const { start, end } = range || {};
  const endEx = end ? nextDay(end) : null;
  const win = (q, col) => {
    let out = q;
    if (start) out = out.gte(col, start);
    if (endEx) out = out.lt(col, endEx);
    return out;
  };

  // SELECT ... INTO on the server: the first row, or none (= EXCLUSIVE).
  const bp = await from('business_profile').select('tax_mode').eq('tenant_id', tenantId).limit(1);
  if (bp?.error) throw bp.error;
  const taxMode = (Array.isArray(bp?.data) ? bp.data[0]?.tax_mode : null) ?? null;

  const sales = await readAll(
    () => win(from('sales').select(SALE_COLS).eq('tenant_id', tenantId).is('deleted_at', null)
      .order('id', { ascending: true }), 'date'),
    'sales', tenantId,
  );
  const receipts = await readAll(
    () => win(from('account_transactions').select(RECEIPT_COLS).eq('tenant_id', tenantId).eq('ref_type', 'SALE')
      .order('id', { ascending: true }), 'date'),
    'sale receipts', tenantId,
  );
  const returns = await readAll(
    () => win(from('sales_returns').select(RETURN_COLS).eq('tenant_id', tenantId)
      .order('id', { ascending: true }), 'date'),
    'sales returns', tenantId,
  );

  // Which of the window's sales have a SALE ledger row at all. Those found in
  // the window need no second look; the rest that could carry an inferred
  // receipt are asked for by id, whatever the row's date.
  const ledgerSaleIds = new Set(receipts.map((a) => String(a.ref_id)));
  const ask = sales
    .filter((s) => (Number(s.paidAmount) || 0) > 0 && !ledgerSaleIds.has(String(s.id)))
    .map((s) => String(s.id));
  for (let i = 0; i < ask.length; i += ID_CHUNK) {
    const chunk = ask.slice(i, i + ID_CHUNK);
    const rows = await readAll(
      () => from('account_transactions').select('id, tenant_id, ref_id').eq('tenant_id', tenantId)
        .eq('ref_type', 'SALE').in('ref_id', chunk).order('id', { ascending: true }),
      'sale receipts', tenantId,
    );
    rows.forEach((a) => ledgerSaleIds.add(String(a.ref_id)));
  }

  return { sales, receipts, returns, ledgerSaleIds, taxMode };
}

const EMPTY = { sales: [], receipts: [], returns: [], ledgerSaleIds: new Set(), taxMode: null };

/** React hook around readGlSales for the report's date window. */
export default function useGlSales(range) {
  const { currentTenantId } = useTenant();
  const [data, setData] = useState(EMPTY);
  const [loading, setLoading] = useState(false);
  const [error, setError] = useState(null);
  const mounted = useRef(true);
  const start = range?.start || null;
  const end = range?.end || null;

  // The latest answer wins: a read on its way when a refresh was shown is older.
  const turn = useRef(0);
  const alone = useReadTogether(async () => {
    if (!currentTenantId) return null;
    const next = await readGlSales((t) => supabase.from(t), currentTenantId, { start, end });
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
      const out = await readGlSales((t) => supabase.from(t), currentTenantId, { start, end });
      if (current()) setData(out);
    } catch (err) {
      console.error('[useGlSales] sales for the general ledger failed to load:', err);
      if (current()) {
        setData(EMPTY);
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
