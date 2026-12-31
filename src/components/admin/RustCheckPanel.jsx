import React, { useCallback, useEffect, useState } from 'react';
import { RefreshCcw } from 'lucide-react';
import { supabase } from '../../lib/supabase';

/**
 * Platform admin: how often the Rust core worked a bill out the same as the
 * web, per shop, last 30 days (rust_check_summary, migration 20270252).
 * Numbers only. A shop is counted when its browser next opens the sales
 * screen on a later day, so today is never in the list.
 */
export const pct = (r) => {
  const n = Number(r.same) + Number(r.known_diff) + Number(r.unknown_diff);
  return n ? `${(Math.floor((Number(r.same) / n) * 10000) / 100).toFixed(2)}%` : '—';
};

const th = 'px-4 py-3 text-[10px] font-black text-muted-foreground uppercase tracking-widest';
const td = 'px-4 py-3 text-[12px] tabular-nums text-ink-primary';

export const RustCheckTable = ({ rows }) => (
  <table className="w-full text-left border-collapse">
    <thead>
      <tr className="bg-canvas/50 border-b border-black/5">
        <th className={th}>Shop</th><th className={th}>Last day</th><th className={`${th} text-right`}>Agreed</th>
        <th className={`${th} text-right`}>Known difference</th><th className={`${th} text-right`}>Not explained</th>
        <th className={`${th} text-right`}>Skipped</th><th className={`${th} text-right`}>Failed</th>
        <th className={`${th} text-right`}>Edited bills: agreed / different</th>
      </tr>
    </thead>
    <tbody className="divide-y divide-black/5">
      {rows.map((r) => (
        <tr key={r.tenant_id}>
          <td className={`${td} font-semibold`}>{r.shop || 'Deleted shop'}</td>
          <td className={td}>{r.last_day}</td>
          <td className={`${td} text-right`}>{r.same} <span className="text-muted-foreground">({pct(r)})</span></td>
          <td className={`${td} text-right`}>{r.known_diff}</td>
          <td className={`${td} text-right ${Number(r.unknown_diff) > 0 ? 'font-bold text-red-600' : ''}`}>{r.unknown_diff}</td>
          <td className={`${td} text-right`}>{r.skipped}</td>
          <td className={`${td} text-right`}>{r.failed}</td>
          <td className={`${td} text-right`}>{r.edited_same} / {r.edited_diff}</td>
        </tr>
      ))}
    </tbody>
  </table>
);

const RustCheckPanel = () => {
  const [state, setState] = useState({ loading: true, rows: [], error: null });
  const load = useCallback(async () => {
    setState((s) => ({ ...s, loading: true }));
    const { data, error } = await supabase.rpc('rust_check_summary', { p_days: 30 });
    if (error) console.error('[admin] rust_check_summary failed:', error);
    setState({ loading: false, rows: error ? [] : (data || []), error: error ? (error.message || String(error)) : null });
  }, []);
  useEffect(() => { load(); }, [load]);

  const { loading, rows, error } = state;
  return (
    <section className="mt-6 glass-panel !p-0 border-black/5 bg-white shadow-sm overflow-hidden" aria-label="Rust core check">
      <div className="flex items-start justify-between gap-4 px-6 py-4">
        <div>
          <h3 className="text-[14px] font-bold text-ink-primary">Rust core check, last 30 days</h3>
          <p className="mt-0.5 text-[12px] text-muted-foreground">
            Every change to a bill on the sales screen is one check. A shop&apos;s day arrives the next time it sells.
          </p>
        </div>
        <button type="button" onClick={load} disabled={loading} className="flex items-center gap-2 text-[12px] font-semibold text-ink-primary">
          <RefreshCcw size={14} className={loading ? 'animate-spin' : ''} />Refresh
        </button>
      </div>
      {error
        ? <p role="alert" className="px-6 pb-5 text-[12px] text-red-600">The counts could not be read: {error}</p>
        : rows.length
          ? <div className="overflow-x-auto"><RustCheckTable rows={rows} /></div>
          : <p className="px-6 pb-5 text-[12px] text-muted-foreground">{loading ? 'Loading…' : 'No counts yet. The check is off for real shops.'}</p>}
    </section>
  );
};

export default RustCheckPanel;
