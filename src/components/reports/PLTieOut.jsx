import React, { useEffect, useRef, useState } from 'react';
import { supabase } from '../../lib/supabase';
import { useTenant } from '../../context/TenantContext';
import { formatCurrency } from '../../lib/utils';
import { useReadTogether } from './reportRefresh';

/**
 * Reconciliation footer — compares a profit report's own totals against the
 * authoritative P&L RPC (get_pl_ranged) for the same period. A report that
 * silently disagrees with the books is how the ₹66k COGS shortfall stayed
 * invisible for weeks; with this, every profit report audits itself on load.
 *
 * revenue/cogs: the report's computed totals. note: expected benign causes
 * of small differences (e.g. bill-level discounts on SKU-level reports).
 */
const PLTieOut = ({ from, to, revenue, cogs = null, note }) => {
  const { currentTenantId } = useTenant();
  const [pl, setPl] = useState(null);

  const ask = () => supabase.rpc('get_pl_ranged', { p_tenant_id: currentTenantId, p_from: from, p_to: to });
  // The latest answer wins: a read on its way when a refresh was shown is older.
  const turn = useRef(0);
  // Compared with the report's own rows, so read again in the same swap as they are.
  const alone = useReadTogether(async () => {
    if (!currentTenantId || !from || !to) return null;
    const { data, error } = await ask();
    if (error) throw error;
    return () => { turn.current += 1; setPl(Array.isArray(data) ? data[0] : data); };
  });

  useEffect(() => {
    if (!currentTenantId || !from || !to) return undefined;
    let dead = false;
    const mine = ++turn.current;
    alone();
    ask()
      .then(({ data }) => { if (!dead && mine === turn.current) setPl(Array.isArray(data) ? data[0] : data); })
      .catch(() => {});
    return () => { dead = true; };
  }, [currentTenantId, from, to]);

  if (!pl) return null;
  const dRev  = Number(revenue || 0) - Number(pl.revenue_net || 0);
  const dCogs = cogs != null ? Number(cogs) - Number(pl.cogs || 0) : 0;
  const ok = Math.abs(dRev) < 1 && Math.abs(dCogs) < 1;

  // Slim text line, not a banner — the check should be present, not loud.
  return (
    <div className={`mt-3 text-[12px] flex flex-wrap items-center gap-x-3 gap-y-0.5 ${
      ok ? 'text-good-text' : 'text-amber-text'}`}>
      <span className="font-medium">{ok ? '✓ Ties to P&L for this period' : '△ Differs from P&L'}</span>
      {!ok && Math.abs(dRev) >= 1 && (
        <span>revenue {dRev > 0 ? '+' : '−'}{formatCurrency(Math.abs(dRev))}</span>
      )}
      {!ok && cogs != null && Math.abs(dCogs) >= 1 && (
        <span>COGS {dCogs > 0 ? '+' : '−'}{formatCurrency(Math.abs(dCogs))}</span>
      )}
      {!ok && note && <span className="text-body">{note}</span>}
    </div>
  );
};

export default PLTieOut;
