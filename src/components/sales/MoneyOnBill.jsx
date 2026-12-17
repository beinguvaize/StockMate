import React, { useEffect, useMemo, useState } from 'react';
import { ArrowDown, Undo2 } from 'lucide-react';
import { RowMenu, MenuItem } from '../ui/RowMenu';
import { supabase } from '../../lib/supabase';
import { dayMonth } from '../../lib/clientView';
import { formatShortDateTime } from '../../lib/utils';
import { billMoney, rupees, methodWords } from '../../lib/reverseCollection';
import { useReverseCollection } from './reverseCollectionContext';

/**
 * "Money on this bill" (mockup reverse-collection s1, s3): the till row, each
 * later collection with what is left to reverse, and each reversal linked
 * under its collection. The row menu appears only for a login that may
 * reverse, on a live bill, and only when the server has the function.
 */
const when = (row) => (row.created_at ? formatShortDateTime(row.created_at) : dayMonth(String(row.date || '').slice(0, 10)) || '');
const dayOnly = (row) => dayMonth(String(row.date || '').slice(0, 10)) || row.date || '';

export function MoneyOnBillView({ money, cur = '₹', canReverse = false, onReverse, justReversed = null, saleRef = '' }) {
  if (!money) return null;
  const { till, tillTotal, collections, netLater, anyReversal } = money;
  if (!till.length && !collections.length && !(justReversed)) {
    return (
      <section aria-label="Money on this bill" className="mt-4" data-testid="money-on-bill">
        <h4 className="mb-1.5 font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">Money on this bill</h4>
        <div className="rounded-xl bg-tile px-3 py-2.5 text-[13px] text-body">Nothing paid at the till and nothing collected later.</div>
      </section>
    );
  }
  return (
    <section aria-label="Money on this bill" className="mt-4" data-testid="money-on-bill">
      <h4 className="mb-1.5 font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">Money on this bill</h4>
      {justReversed && (
        <p role="status" data-testid="reverse-done-line" className="mb-2 rounded-xl bg-out-soft px-3 py-2 text-[12.5px] text-out">
          {rupees(justReversed.amount, cur)} was reversed today{saleRef ? ` on ${saleRef}` : ''}.
        </p>
      )}
      <div className="grid gap-1.5">
        <div className="flex items-center gap-2.5 rounded-xl bg-tile px-3 py-2.5">
          <span className="grid h-7 w-7 shrink-0 place-items-center rounded-full bg-well text-[12px] text-body" aria-hidden="true">{cur}</span>
          <span className="min-w-0 flex-1">
            <b className="block font-tight text-[13.5px] font-semibold">At the till</b>
            <small className="block text-[12px] text-mute">{till.length ? `${dayOnly(till[0])} · ${methodWords(till[0].mode)}` : 'Nothing paid at the till'}</small>
          </span>
          <b className="font-tight text-[13.5px] font-semibold tabular-nums">{rupees(tillTotal, cur)}</b>
        </div>
        {collections.map((c) => (
          <React.Fragment key={c.row.id}>
            <div className="flex items-center gap-2.5 rounded-xl bg-surface px-3 py-2.5 shadow-[inset_0_0_0_1px_var(--color-line)]" data-testid="collection-row">
              <span className="grid h-7 w-7 shrink-0 place-items-center rounded-full bg-good-soft text-good-text"><ArrowDown size={14} /></span>
              <span className="min-w-0 flex-1">
                <b className="block font-tight text-[13.5px] font-semibold">Collected later</b>
                <small className="block text-[12px] text-mute">{when(c.row)} · {methodWords(c.row.mode)}</small>
              </span>
              <span className="text-right">
                <b className="block font-tight text-[13.5px] font-semibold tabular-nums">{rupees(c.amount, cur)}</b>
                {canReverse && c.left > 0 && <small className="block text-[11.5px] text-mute" data-testid="left-to-reverse">{rupees(c.left, cur)} left to reverse</small>}
              </span>
              {canReverse && c.left > 0 && (
                <RowMenu label={`Actions for the ${dayOnly(c.row)} collection`}>
                  {(close) => (
                    <MenuItem icon={Undo2} hint={`Money goes back out of ${methodWords(c.row.mode)}`} onClick={() => { close(); onReverse(c); }}>Reverse collection</MenuItem>
                  )}
                </RowMenu>
              )}
            </div>
            {c.reversals.map((r) => (
              <div key={r.id} className="ml-5 flex items-center gap-2.5 rounded-xl bg-out-soft px-3 py-2.5 text-out" data-testid="reversal-row">
                <Undo2 size={14} className="shrink-0" />
                <span className="min-w-0 flex-1">
                  <b className="block font-tight text-[13px] font-semibold">Collection reversed</b>
                  <small className="block text-[12px]">{when(r)} · {methodWords(r.mode)}</small>
                </span>
                <b className="font-tight text-[13.5px] font-semibold tabular-nums">−{rupees(r.amount, cur)}</b>
              </div>
            ))}
          </React.Fragment>
        ))}
      </div>
      {anyReversal && (
        <div className="mt-2 flex justify-between px-1 text-[12.5px] text-body"><span>Net collected later</span><b className="font-tight font-semibold tabular-nums text-ink">{rupees(netLater, cur)}</b></div>
      )}
    </section>
  );
}

export default function MoneyOnBill({ sale, tenantId, live = true }) {
  const ctx = useReverseCollection();
  const [rows, setRows] = useState(null);
  const saleId = sale?.id;
  useEffect(() => {
    if (!saleId || !tenantId) return undefined;
    let alive = true;
    supabase.from('account_transactions').select('*')
      .eq('tenant_id', tenantId).eq('ref_type', 'SALE').eq('ref_id', saleId)
      .then(({ data, error }) => {
        if (!alive) return;
        if (error) { console.error('[bill money] read failed:', error); setRows(null); return; }
        setRows(data || []);
      });
    return () => { alive = false; };
  }, [saleId, tenantId, ctx.version]);
  const money = useMemo(() => (rows ? billMoney(rows, saleId) : null), [rows, saleId]);
  const done = ctx.lastReversed && ctx.lastReversed.saleId === saleId ? ctx.lastReversed : null;
  const ref = String(saleId || '').split('-').pop();
  return (
    <MoneyOnBillView money={money} cur={ctx.cur} canReverse={ctx.canReverse && live} justReversed={done} saleRef={ref ? `Bill ${ref}` : ''}
      onReverse={(c) => ctx.open({ saleId, collectionId: c.row.id })} />
  );
}
