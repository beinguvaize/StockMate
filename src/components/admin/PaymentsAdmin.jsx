/**
 * PaymentsAdmin: online plan payments across every shop (global admins only).
 *
 * Reads through admin_list_billing_orders / admin_billing_month_totals
 * (20270175), which refuse anyone who is not a global admin on the server.
 * Paid orders and orders that were opened but never paid are listed apart;
 * test-mode rows are tagged TEST and kept out of the month's live total.
 */
import React, { useCallback, useEffect, useState } from 'react';
import { CreditCard, RefreshCcw } from 'lucide-react';
import { supabase } from '../../lib/supabase';
import { rupeesText } from '../../lib/billing';
import { shopDateText } from '../../lib/paidPlan';

const PAGE = 25;

function OrdersTable({ title, paid, refreshKey }) {
  const [rows, setRows] = useState([]);
  const [total, setTotal] = useState(0);
  const [page, setPage] = useState(0);
  const [error, setError] = useState(null);
  const [loading, setLoading] = useState(true);

  const load = useCallback(async () => {
    setLoading(true); setError(null);
    const { data, error: e } = await supabase.rpc('admin_list_billing_orders', { p_paid: paid, p_limit: PAGE, p_offset: page * PAGE });
    if (e) { setError(e.message); setRows([]); setTotal(0); }
    else { setRows(data || []); setTotal(Number(data?.[0]?.total_count || 0)); }
    setLoading(false);
  }, [paid, page]);
  useEffect(() => { load(); }, [load, refreshKey]);

  const pages = Math.max(1, Math.ceil(total / PAGE));
  return (
    <div className="glass-panel !p-0 border-black/5 bg-white overflow-hidden shadow-premium">
      <div className="px-6 py-4 flex items-center justify-between border-b border-black/5">
        <h3 className="text-[11px] font-black text-ink-primary uppercase tracking-widest">{title} <span className="text-muted-foreground">({total})</span></h3>
        {pages > 1 && (
          <div className="flex items-center gap-2 text-[10px] font-bold">
            <button disabled={page === 0} onClick={() => setPage((p) => p - 1)} className="px-2 py-1 rounded border border-black/10 disabled:opacity-40">Prev</button>
            <span>{page + 1} / {pages}</span>
            <button disabled={page + 1 >= pages} onClick={() => setPage((p) => p + 1)} className="px-2 py-1 rounded border border-black/10 disabled:opacity-40">Next</button>
          </div>
        )}
      </div>
      {error ? (
        <p role="alert" className="px-6 py-6 text-[12px] font-bold text-red-600">Could not load payments: {error}</p>
      ) : (
        <table className="w-full text-left border-collapse">
          <thead>
            <tr className="bg-muted border-b border-black/5">
              {['Shop', 'Plan', 'Amount', 'Mode', 'Status', 'Paid via', paid === false ? 'Opened' : 'Paid at', 'Period end'].map((h) => (
                <th key={h} className="px-4 py-3 text-[10px] font-black text-muted-foreground uppercase tracking-widest">{h}</th>
              ))}
            </tr>
          </thead>
          <tbody className="divide-y divide-black/5">
            {rows.map((r) => {
              const test = r.mode !== 'live';
              return (
                <tr key={r.razorpay_order_id} className={test ? 'bg-amber-50/50' : ''}>
                  <td className="px-4 py-3 text-[12px] font-bold text-ink-primary">{r.shop_name || r.tenant_id}</td>
                  <td className="px-4 py-3 text-[11px] font-bold">{r.plan}</td>
                  <td className="px-4 py-3 text-[12px] font-bold tabular-nums">{rupeesText(r.amount_paise)}</td>
                  <td className="px-4 py-3">
                    <span className={`text-[9px] font-black px-2 py-0.5 rounded-full border ${test ? 'bg-amber-100 text-amber-800 border-amber-300' : 'bg-emerald-50 text-emerald-700 border-emerald-200'}`}>{test ? 'TEST' : 'LIVE'}</span>
                  </td>
                  <td className="px-4 py-3 text-[11px] font-bold">{r.status === 'paid' ? 'PAID' : 'NOT PAID'}</td>
                  <td className="px-4 py-3 text-[11px]">{r.paid_via || '—'}</td>
                  <td className="px-4 py-3 text-[11px]">{shopDateText(r.status === 'paid' ? r.paid_at : r.created_at, 'Asia/Kolkata') || '—'}</td>
                  <td className="px-4 py-3 text-[11px]">{shopDateText(r.period_end, 'Asia/Kolkata') || '—'}</td>
                </tr>
              );
            })}
            {!loading && rows.length === 0 && (
              <tr><td colSpan="8" className="px-6 py-8 text-center text-[11px] font-bold text-muted-foreground">None.</td></tr>
            )}
          </tbody>
        </table>
      )}
    </div>
  );
}

export default function PaymentsAdmin() {
  const [totals, setTotals] = useState(null);
  const [error, setError] = useState(null);
  const [refreshKey, setRefreshKey] = useState(0);

  useEffect(() => {
    let live = true;
    supabase.rpc('admin_billing_month_totals').then(({ data, error: e }) => {
      if (!live) return;
      if (e) setError(e.message); else { setError(null); setTotals(data); }
    });
    return () => { live = false; };
  }, [refreshKey]);

  return (
    <div className="space-y-6">
      <div className="flex items-center justify-between">
        <h2 className="text-sm font-black text-ink-primary uppercase tracking-widest flex items-center gap-3">
          <CreditCard size={16} className="text-accent-signature" />
          Plan payments
        </h2>
        <button onClick={() => setRefreshKey((k) => k + 1)} className="p-2 hover:bg-black/5 rounded-pill text-muted-foreground" title="Refresh">
          <RefreshCcw size={14} />
        </button>
      </div>
      {error ? (
        <p role="alert" className="text-[12px] font-bold text-red-600">Could not load totals: {error}</p>
      ) : (
        <div className="grid grid-cols-1 md:grid-cols-3 gap-5">
          <div className="glass-panel border-black/5 bg-white p-5">
            <p className="text-[10px] font-bold text-muted-foreground uppercase tracking-widest">This month, live</p>
            <p className="text-2xl font-black text-ink-primary tabular-nums">{totals ? rupeesText(totals.live_paid_paise) : '—'}</p>
            <p className="text-[11px] font-semibold text-muted-foreground">{totals ? `${totals.live_paid_count} paid` : ''}</p>
          </div>
          <div className="glass-panel border-black/5 bg-amber-50/60 p-5">
            <p className="text-[10px] font-bold text-amber-800 uppercase tracking-widest">This month, test mode (not counted)</p>
            <p className="text-2xl font-black text-amber-900 tabular-nums">{totals ? rupeesText(totals.test_paid_paise) : '—'}</p>
            <p className="text-[11px] font-semibold text-amber-800">{totals ? `${totals.test_paid_count} test payment${totals.test_paid_count === 1 ? '' : 's'}` : ''}</p>
          </div>
          <div className="glass-panel border-black/5 bg-white p-5">
            <p className="text-[10px] font-bold text-muted-foreground uppercase tracking-widest">This month, opened but not paid</p>
            <p className="text-2xl font-black text-ink-primary tabular-nums">{totals ? totals.unpaid_count : '—'}</p>
            <p className="text-[11px] font-semibold text-muted-foreground">Abandoned, or a checkout still open</p>
          </div>
        </div>
      )}
      <OrdersTable title="Paid" paid refreshKey={refreshKey} />
      <OrdersTable title="Opened, not paid" paid={false} refreshKey={refreshKey} />
    </div>
  );
}
