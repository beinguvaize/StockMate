/**
 * Bills: no GST recorded (board wpgst-06), and the same list for bills with
 * no supplier bill number. Reached from the register's "No GST recorded"
 * button and from the GSTR-3B section 4 reminders.
 */
import React, { useMemo, useState } from 'react';
import { X, AlertTriangle, ChevronDown } from 'lucide-react';
import { STATE_LABEL } from '../lib/register';
import { billNoShort } from '../../../lib/billNumbers';
import { reminderBills, periodLabel, REMINDER_MODES } from '../lib/gstReminderList';
import { NewBadge } from './PurchaseGstParts';

const PAGE = 6;
const money = (n) => Number(n || 0).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 });
const day = (d) => {
  const [y, m, dd] = String(d || '').slice(0, 10).split('-').map(Number);
  return y ? new Date(Date.UTC(y, m - 1, dd)).toLocaleDateString('en-IN', { day: 'numeric', month: 'short', timeZone: 'UTC' }) : '';
};
const SORTS = {
  new: { label: 'Newest', fn: (a, b) => String(b.date).localeCompare(String(a.date)) },
  old: { label: 'Oldest', fn: (a, b) => String(a.date).localeCompare(String(b.date)) },
  amt: { label: 'Amount', fn: (a, b) => (b.total || 0) - (a.total || 0) },
};
const STATE_TONE = { paid: 'text-good-text', over: 'text-bad-text', part: 'text-amber-text', due: 'text-amber-text' };

export default function GstReminderBills({
  bills = [], mode = 'none', from = '', to = '', billKeys = null, productById = {}, onClose, onEdit, onOpenBill,
}) {
  const [sup, setSup] = useState('');
  const [sort, setSort] = useState('new');
  const [limit, setLimit] = useState(PAGE);
  const all = useMemo(() => reminderBills(bills, { mode, from, to, billKeys }), [bills, mode, from, to, billKeys]);
  const suppliers = useMemo(() => {
    const m = new Map();
    for (const b of all) if (b.supplier_id) m.set(b.supplier_id, b.supplier?.name || b.supplier_name || b.supplier_id);
    return [...m].sort((a, b) => String(a[1]).localeCompare(String(b[1])));
  }, [all]);
  const shown = useMemo(() => all.filter((b) => !sup || b.supplier_id === sup).sort(SORTS[sort].fn), [all, sup, sort]);
  const total = shown.reduce((s, b) => s + (Number(b.total) || 0), 0);
  const label = REMINDER_MODES[mode]?.label || REMINDER_MODES.none.label;
  const period = periodLabel(from, to);
  const nb = shown.length;
  const billsWord = `${nb} bill${nb === 1 ? '' : 's'}`;

  const fbtn = 'relative inline-flex h-[34px] items-center gap-1.5 rounded-pill bg-surface pl-3.5 pr-8 font-tight text-[13px] font-semibold shadow-[inset_0_0_0_1px_var(--color-line)]';
  const th = 'border-b border-line px-3.5 py-2.5 text-left font-tight text-[12px] font-semibold text-mute whitespace-nowrap';
  const td = 'border-b border-sep px-3.5 py-[11px] align-middle';

  return (
    <div data-testid="gst-reminder-bills">
      <div className="mb-3 flex flex-wrap items-center gap-2">
        <span className="inline-flex h-[34px] items-center gap-2 rounded-pill bg-ink pl-3.5 pr-2 font-tight text-[13px] font-semibold text-white">
          {label}{period ? ` · ${period}` : ''}
          <button type="button" aria-label="Back to all bills" onClick={onClose}
            className="grid h-5 w-5 place-items-center rounded-xl bg-white/20"><X size={11} strokeWidth={2.6} /></button>
        </span>
        <NewBadge />
        <label className={fbtn}>
          <span className="text-mute">Supplier</span>
          <select aria-label="Supplier" value={sup} onChange={(e) => { setSup(e.target.value); setLimit(PAGE); }}
            className="absolute inset-0 cursor-pointer opacity-0">
            <option value="">All</option>
            {suppliers.map(([id, nm]) => <option key={id} value={id}>{nm}</option>)}
          </select>
          <span>{sup ? suppliers.find(([id]) => id === sup)?.[1] : 'All'}</span>
          <ChevronDown size={14} className="absolute right-3 text-mute" />
        </label>
        <label className={`${fbtn} ml-auto`}>
          <span className="text-mute">Sort</span>
          <select aria-label="Sort" value={sort} onChange={(e) => setSort(e.target.value)} className="absolute inset-0 cursor-pointer opacity-0">
            {Object.entries(SORTS).map(([k, s]) => <option key={k} value={k}>{s.label}</option>)}
          </select>
          <span>{SORTS[sort].label}</span>
          <ChevronDown size={14} className="absolute right-3 text-mute" />
        </label>
      </div>

      <div className="mb-3 flex items-start gap-2.5 rounded-xl bg-[#FFF6DD] px-3.5 py-[11px] text-[13px] leading-[1.45] text-[#8A5A00]">
        <AlertTriangle size={14} strokeWidth={2.4} className="mt-0.5 shrink-0" />
        {mode === 'nobillno' ? (
          <span>
            <b className="font-tight text-[13.5px] font-semibold">{billsWord} {nb === 1 ? 'has' : 'have'} no supplier bill number.</b>{' '}
            GSTR-2B matches bills by the number the supplier printed. Open each and type it as printed.
          </span>
        ) : (
          <span>
            <b className="font-tight text-[13.5px] font-semibold">{billsWord}, ₹{money(total)}, {nb === 1 ? 'has' : 'have'} no GST recorded.</b>{' '}
            No credit is counted for them in GSTR-3B. Open each and add the GST % from the paper bill; a bill leaves this list once every line has a rate.
          </span>
        )}
      </div>

      <div className="overflow-x-auto rounded-[14px] border border-line bg-surface">
        <table className="w-full border-collapse text-[13px] tabular-nums">
          <thead className="bg-tile">
            <tr>
              <th className={th}>Bill no. · date</th><th className={th}>Supplier</th><th className={th}>Items</th>
              <th className={th}>Status</th><th className={`${th} text-right`}>Amount</th>
              <th className={th}>{mode === 'nobillno' ? 'Bill no.' : 'GST'}</th>
            </tr>
          </thead>
          <tbody>
            {shown.slice(0, limit).map((b) => {
              const first = productById[b.lines?.[0]?.linked_product_id]?.name || '';
              const more = (b.lines?.length || 0) - 1;
              return (
                <tr key={b.id} data-testid="reminder-row" className="cursor-pointer hover:bg-tile" onClick={() => onOpenBill?.(b)}>
                  <td className={td}>
                    <b className={`block font-tight text-[13.5px] font-semibold ${b.bill_no ? '' : 'text-mute'}`}>{b.bill_no ? billNoShort(b) : 'No bill no.'}</b>
                    <small className="text-[12px] text-mute">{day(b.date)}</small>
                  </td>
                  <td className={td}>
                    <b className="block font-tight text-[13.5px] font-semibold">{b.supplier?.name || b.supplier_name}</b>
                    {b.supplier?.city && <small className="text-[12px] text-mute">{b.supplier.city}</small>}
                  </td>
                  <td className={td}>
                    {first}{more > 0 && <small className="ml-1 text-[12px] text-mute">+{more} more</small>}
                  </td>
                  <td className={`${td} font-tight font-semibold ${STATE_TONE[b.state] || ''}`}>{STATE_LABEL[b.state] || ''}</td>
                  <td className={`${td} text-right font-tight font-semibold`}>{money(b.total)}</td>
                  <td className={td}>
                    <span className="mr-2 text-[12.5px] text-mute">{mode === 'nobillno' ? 'Missing' : 'Not recorded'}</span>
                    <button type="button" onClick={(e) => { e.stopPropagation(); onEdit?.(b); }}
                      className="font-tight text-[12.5px] font-semibold text-amber-text hover:underline underline-offset-2">
                      {mode === 'nobillno' ? 'Add bill no.' : 'Add GST'}
                    </button>
                  </td>
                </tr>
              );
            })}
            {nb === 0 && (
              <tr><td colSpan={6} className="px-3.5 py-8 text-center text-[13px] text-mute">
                {mode === 'nobillno' ? 'Every bill in this period has a supplier bill number.' : 'Every bill in this period has GST recorded.'}
              </td></tr>
            )}
          </tbody>
        </table>
      </div>
      {nb > limit && (
        <button type="button" onClick={() => setLimit(nb)}
          className="mt-3 font-tight text-[13px] font-semibold text-amber-text hover:underline underline-offset-2">
          Show {nb - limit} more
        </button>
      )}
    </div>
  );
}
