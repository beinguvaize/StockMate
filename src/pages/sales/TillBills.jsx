import React, { useMemo, useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { CheckCircle2, Monitor } from 'lucide-react';
import { useAuth } from '../../context/AuthContext';
import { useTenant } from '../../context/TenantContext';
import { useTillBillList, resolveTillBill, fetchTillSummary } from '../../hooks/useTillBills';
import {
  canReviewTillBills, filterItems, groupItems, tillsIn, devicePrefixes, tillOf, billLabel, whenOf, whenLabel,
  cashierOf, describeItem, amountOf, waitingLabel, isRefused, dealtWithLabel,
} from '../../lib/tillBills';
import { formatShortDateTime } from '../../lib/utils';
import { FilterPills } from '../../components/ui/Tabs';
import { Badge } from '../../components/ui/badge';
import { Button } from '../../components/ui/button';
import { Table, TableHeader, TableBody, TableRow, TableHead, TableCell } from '../../components/ui/table';
import { SkeletonRows } from '../../components/ui/States';
import TillBillPanel from './components/TillBillPanel';
import { usePlanLock } from '../../context/planLockState';

/**
 * Sales › Till bills: bills the desktop till sent that the server refused
 * (not in the books) or booked and flagged. Web boards of the approved
 * mockup (rust-desktop-plan/till-attention-screens.html).
 *
 * Reads: till_exceptions_list (+ name lookups). Writes: till_exception_resolve
 * only (Set aside / Mark as seen). Sending a refused bill again happens on the
 * till; this page only says where. There is deliberately no "make this sale on
 * the web instead": the till would later send the same bill and double-book.
 */
const COLS = 8;

const TillTile = ({ prefix, refused }) => (
  <span className={`inline-grid h-7 min-w-7 place-items-center rounded-[9px] px-1.5 font-tight text-[11.5px] font-semibold ${refused ? 'bg-bad-soft text-bad-text' : 'bg-tile text-ink-2'}`}>
    {prefix || <Monitor size={13} aria-label="Till" />}
  </span>
);

export function TillBillsView({
  items, counts, lookups, loading, error, filter, onFilter, till, onTill, now = new Date(),
  onOpen, onRetry,
}) {
  const devicePrefix = useMemo(() => devicePrefixes(items), [items]);
  const shown = filterItems(items, { filter, till, devicePrefix });
  const done = filter === 'done';
  const groups = done ? (shown.length ? [{ key: 'done', label: null, items: shown }] : []) : groupItems(shown);
  const tills = tillsIn(items, devicePrefix);
  const openN = counts?.open ?? 0;

  return (
    <div className="flex flex-col pb-16">
      <div className="m-rise mb-4">
        <span className="font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">From your desktop tills</span>
        <h1 className="mt-1 font-tight text-[22px] font-semibold leading-[1.15] tracking-[-0.02em] text-ink">
          {counts == null ? 'Till bills' : openN === 0 ? 'All clear' : `${openN} ${openN === 1 ? 'bill needs' : 'bills need'} a look`}
        </h1>
        <p className="mt-1 text-[13px] text-body">Refused bills are not in your books until they are sent again. Flagged bills are booked.</p>
      </div>

      <div className="m-rise flex flex-wrap items-center gap-2.5 mb-3" style={{ '--i': 1 }}>
        <FilterPills ariaLabel="Till bills" value={filter} onChange={onFilter}
          items={[
            { key: 'open', label: 'All open', count: counts?.open },
            { key: 'refused', label: 'Refused', count: counts?.refused },
            { key: 'flagged', label: 'Flagged', count: counts?.flagged },
            { key: 'done', label: 'Dealt with', count: counts?.done },
          ]} />
        <div className="flex-1" />
        {tills.length > 1 && (
          <select aria-label="Till" value={till} onChange={(e) => onTill(e.target.value)}
            className="h-9 rounded-pill bg-well px-3.5 font-tight text-[13px] font-semibold text-ink-2 outline-none">
            <option value="all">All tills</option>
            {tills.map((p) => <option key={p} value={p}>{p}</option>)}
          </select>
        )}
      </div>

      {error && (
        <div role="alert" className="m-rise mb-3 flex items-center justify-between gap-3 rounded-xl bg-amber-soft px-3.5 py-2.5 text-[13px] text-amber-text">
          <span>Could not read till bills. The server said: {error}</span>
          <Button variant="secondary" size="xs" className="bg-surface" onClick={onRetry}>Try again</Button>
        </div>
      )}

      <div className="m-rise min-w-0" style={{ '--i': 2 }}>
        <Table>
          <TableHeader>
            <tr>
              <TableHead>Till</TableHead>
              <TableHead>Bill</TableHead>
              <TableHead>When</TableHead>
              <TableHead>Cashier</TableHead>
              <TableHead>What happened</TableHead>
              <TableHead numeric>Amount</TableHead>
              <TableHead>Status</TableHead>
              <TableHead>{done ? 'Dealt with' : 'Waiting'}</TableHead>
            </tr>
          </TableHeader>
          <TableBody>
            {loading && !items.length ? (
              <tr><td colSpan={COLS}><SkeletonRows rows={4} /></td></tr>
            ) : groups.length === 0 ? (
              <tr>
                <td colSpan={COLS} className="px-4 pt-14 pb-16 text-center text-[13px] text-body" data-testid="till-empty">
                  {done ? (
                    <>
                      <b className="mb-1 block font-tight text-[15px] font-semibold text-ink">Nothing dealt with yet</b>
                      Bills you set aside or mark as seen will be listed here.
                    </>
                  ) : filter === 'open' && till === 'all' ? (
                    <>
                      <span className="mx-auto mb-3 grid h-12 w-12 place-items-center rounded-[14px] bg-good-soft text-good-text"><CheckCircle2 size={22} strokeWidth={1.8} /></span>
                      <b className="mb-1 block font-tight text-[15px] font-semibold text-ink">Nothing needs attention</b>
                      Every bill your tills have sent is in your books.
                      {counts?.done > 0 && (
                        <div className="mt-4">
                          <Button variant="secondary" size="sm" onClick={() => onFilter('done')}>See what was dealt with · {counts.done}</Button>
                        </div>
                      )}
                    </>
                  ) : (
                    <b className="block font-tight text-[15px] font-semibold text-ink">
                      {filter === 'refused' ? 'No refused bills' : filter === 'flagged' ? 'No flagged bills' : 'Nothing for this till'}
                    </b>
                  )}
                </td>
              </tr>
            ) : groups.map((g) => (
              <React.Fragment key={g.key}>
                {g.label && (
                  <tr>
                    <td colSpan={COLS} className={`px-3.5 pt-4 pb-1.5 font-tight text-[11px] font-semibold uppercase tracking-[0.07em] ${g.key === 'refused' ? 'text-bad-text' : 'text-mute'}`}>
                      {g.label}
                    </td>
                  </tr>
                )}
                {g.items.map((it) => {
                  const refused = isRefused(it);
                  const what = describeItem(it, lookups);
                  const amount = amountOf(it, lookups);
                  return (
                    <TableRow key={it.id} onClick={() => onOpen(it)} className="cursor-pointer" data-testid="till-row">
                      <TableCell><TillTile prefix={tillOf(it, devicePrefix)} refused={refused && !done} /></TableCell>
                      <TableCell className="whitespace-nowrap font-tight text-[13.5px] font-semibold text-ink">{billLabel(it)}</TableCell>
                      <TableCell className="whitespace-nowrap text-ink-2">{whenLabel(whenOf(it, lookups), now)}</TableCell>
                      <TableCell className="whitespace-nowrap text-ink-2">{cashierOf(it, lookups) || ''}</TableCell>
                      <TableCell>
                        <span className="block font-tight text-[13.5px] font-semibold text-ink">{what.title}</span>
                        {what.sub && <span className="block text-[12px] text-mute">{what.sub}</span>}
                      </TableCell>
                      <TableCell numeric className="whitespace-nowrap">{amount || ''}</TableCell>
                      <TableCell>
                        {done ? <Badge tone="neutral">{refused ? 'Set aside' : 'Seen'}</Badge>
                          : refused ? <Badge tone="bad">Refused</Badge> : <Badge tone="warn">Flagged</Badge>}
                      </TableCell>
                      <TableCell className="whitespace-nowrap text-ink-2">
                        {done ? <span title={dealtWithLabel(it)}>{formatShortDateTime(it.resolved_at)}</span> : waitingLabel(it.first_at, now)}
                      </TableCell>
                    </TableRow>
                  );
                })}
              </React.Fragment>
            ))}
          </TableBody>
        </Table>
      </div>
      {shown.length > 0 && (
        <div className="px-1 pt-3.5 flex flex-wrap justify-between gap-2 text-[12.5px] text-body">
          <span>{done ? `${shown.length} dealt with · newest first` : `${shown.length} open · refused first, then newest first`}</span>
          <span className="text-mute">Cashier and till come from the bill as sent</span>
        </div>
      )}
    </div>
  );
}

export default function TillBills() {
  // Plan ended (20270210): checked again at Save; the form is kept as typed.
  const { blocked: planBlocked } = usePlanLock();
  const navigate = useNavigate();
  const { currentUser } = useAuth();
  const { currentTenantId } = useTenant();
  const allowed = canReviewTillBills(currentUser);
  const [filter, setFilter] = useState('open');
  const [till, setTill] = useState('all');
  const [openId, setOpenId] = useState(null);
  const list = useTillBillList(currentTenantId, { done: filter === 'done', enabled: allowed });
  const devicePrefix = useMemo(() => devicePrefixes(list.items), [list.items]);
  const openItem = openId ? list.items.find((i) => i.id === openId) : null;

  if (!allowed) {
    return (
      <div className="px-4 pt-14 pb-16 text-center text-[13px] text-body" data-testid="till-no-access">
        <b className="mb-1 block font-tight text-[15px] font-semibold text-ink">Till bills are for the owner</b>
        Only the owner, or a login allowed to edit sales, can see bills from the desktop tills.
      </div>
    );
  }

  const onResolve = async (note) => {
    if (planBlocked()) return;
    const r = await resolveTillBill(openItem.id, note);
    if (r.ok) {
      setOpenId(null);
      await list.refetch();
      fetchTillSummary(currentTenantId);
    }
    return r;
  };

  const back = { to: '/sales/till-bills', name: 'Till bills' };
  return (
    <>
      <TillBillsView items={list.items} counts={list.counts} lookups={list.lookups} loading={list.loading} error={list.error}
        filter={filter} onFilter={(f) => { setFilter(f); setOpenId(null); }} till={till} onTill={setTill}
        onOpen={(it) => setOpenId(it.id)} onRetry={list.refetch} />
      {openItem && (
        <TillBillPanel item={openItem} lookups={list.lookups} devicePrefix={devicePrefix}
          onClose={() => setOpenId(null)} onResolve={onResolve}
          onAddStock={(pid) => navigate(`/purchases?reorder=${encodeURIComponent(pid)}`)}
          onCorrectStock={() => navigate('/inventory')}
          onCollect={(cid) => navigate(`/clients/settle/${encodeURIComponent(cid)}`)}
          onOpenBill={(sid) => navigate('/sales', { state: { openSaleId: sid, back } })} />
      )}
    </>
  );
}
