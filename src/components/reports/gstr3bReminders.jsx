/**
 * GSTR-3B section 4 reminder lines (board wpgst-07). Each one opens what is
 * behind it: the bills with no GST recorded, the supplier with no GSTIN, the
 * bills with no supplier bill number. Figures are get_gstr3b_inward's.
 */
import React from 'react';
import { Info } from 'lucide-react';
import { formatINR } from '../../utils/financialCalculations';
import { periodLabel } from '../../pages/purchases/lib/gstReminderList';

const plural = (n, one, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;

/** "in November" for a whole month, else "in 1 Nov – 15 Nov 2026". */
export function periodWords(range = {}) {
  const p = periodLabel(range.from, range.to);
  if (!p) return 'in this period';
  return /^[A-Z][a-z]+ \d{4}$/.test(p) ? `in ${p.split(' ')[0]}` : `in ${p}`;
}

/** The lines to show, plain data so they can be tested without a DOM. */
export function reminderLines(reminders, range = {}) {
  const r = reminders || {};
  const out = [];
  const q = `from=${encodeURIComponent(range.from || '')}&to=${encodeURIComponent(range.to || '')}`;
  const nr = r.notRecorded || {};
  if (nr.bills > 0) {
    out.push({
      key: 'not-recorded', tone: 'amber',
      text: `${plural(nr.bills, 'purchase')} ${periodWords(range)} ${nr.bills === 1 ? 'has' : 'have'} no GST recorded, so no credit is counted for ${nr.bills === 1 ? 'it' : 'them'}.`,
      action: 'See them ›', to: `/purchases?gst=none&${q}`, state: { billKeys: nr.billKeys || [] },
    });
  }
  const ng = r.noGstin || {};
  if (ng.bills > 0) {
    const names = (ng.suppliers || []).map((s) => s.name).filter(Boolean);
    const one = (ng.suppliers || []).length === 1 ? ng.suppliers[0] : null;
    out.push({
      key: 'no-gstin', tone: 'neutral',
      text: `${formatINR(ng.tax)} is not claimable: ${plural(ng.bills, 'bill')} from ${names.length === 1 ? 'a supplier' : 'suppliers'} with no GSTIN saved${names.length ? ` (${names.join(', ')})` : ''}.`,
      action: 'Add GSTIN ›', to: one?.id ? `/suppliers/ledger/${encodeURIComponent(one.id)}` : '/suppliers',
    });
  }
  const nb = r.noBillNo || {};
  if (nb.bills > 0) {
    out.push({
      key: 'no-bill-no', tone: 'neutral',
      text: `${plural(nb.bills, 'bill')} ${nb.bills === 1 ? 'has' : 'have'} no supplier bill number`,
      action: 'See them ›', to: `/purchases?gst=nobillno&${q}`, state: { billKeys: nb.billKeys || [] },
    });
  }
  return out;
}

export function Section4Reminders({ reminders, range, navigate }) {
  const lines = reminderLines(reminders, range);
  if (!lines.length) return null;
  return (
    <div className="no-print mb-3" data-testid="gstr3b-s4-reminders">
      {lines.map((l) => (
        <div key={l.key} data-testid={`reminder-${l.key}`}
          className={`mb-2 flex items-start gap-2.5 rounded-xl px-3.5 py-[11px] text-[13px] leading-[1.45] ${
            l.tone === 'amber' ? 'bg-[#FFF6DD] text-[#8A5A00]' : 'border border-line bg-tile text-body'}`}>
          <Info size={14} strokeWidth={2.4} className="mt-0.5 shrink-0" />
          <span className="flex-1">{l.text}</span>
          <button type="button" onClick={() => navigate?.(l.to, l.state ? { state: l.state } : undefined)}
            className={`ml-1 whitespace-nowrap font-tight text-[13px] font-semibold ${l.tone === 'amber' ? 'text-amber-text' : 'text-ink'}`}>
            {l.action}
          </button>
        </div>
      ))}
    </div>
  );
}
