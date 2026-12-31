/**
 * Parts of the GSTR-3B page (web redesign, approved 7 Dec; boards A–E):
 * the period controls, the Download menu, the sum at the top and the section
 * rows that open in place. Presentation only: every figure comes in as a prop.
 */
import React, { useEffect, useRef, useState } from 'react';
import {
  Calendar, ChevronDown, ChevronLeft, ChevronRight, Download, FileSpreadsheet,
  FileCode2, FileText,
} from 'lucide-react';
import { cn, todayISOInAppTZ } from '../../lib/utils';
import { formatINR } from '../../utils/financialCalculations';
import { exportToCSV, exportExcel, printReport, safeFilename } from '../../lib/reportExport';
import { Chevron } from '../motion/Expand';
import { DateField, ExportMenu } from './frame';
import ReportTable from './ReportTable';
import { exportColumns, fmtCell, tableHtml } from './gstr3bScreen';

const MENU = 'menu-pop absolute z-40 mt-2 rounded-[14px] bg-surface p-1.5 shadow-[0_0_0_1px_rgba(17,20,24,.06),0_18px_40px_-14px_rgba(17,20,24,.35)]';
const PILL = 'm-press inline-flex h-[36px] items-center gap-1.5 whitespace-nowrap rounded-pill px-3.5 font-tight text-[13px] font-semibold';

/** Closes a popover on an outside press or Escape. */
function usePopover() {
  const [open, setOpen] = useState(false);
  const ref = useRef(null);
  useEffect(() => {
    if (!open) return undefined;
    const down = (e) => { if (ref.current && !ref.current.contains(e.target)) setOpen(false); };
    const key = (e) => { if (e.key === 'Escape') setOpen(false); };
    document.addEventListener('mousedown', down);
    document.addEventListener('keydown', key);
    return () => { document.removeEventListener('mousedown', down); document.removeEventListener('keydown', key); };
  }, [open]);
  return { open, setOpen, ref };
}

const money = (v) => (v === null || v === undefined ? '—' : formatINR(v));
const paren = (v) => (v < 0 ? `(${formatINR(Math.abs(v))})` : formatINR(v));
const Skel = ({ w = 'w-24', h = 'h-5' }) => <span className={cn('inline-block animate-pulse rounded-md bg-black/[0.06] align-middle', w, h)} />;

/* ── Period: the "Month" menu (presets + From/To) and the month stepper ───── */
export function PeriodControls({ presets, preset, range, menuLabel, stepLabel, onPreset, onFrom, onTo, onStep }) {
  const { open, setOpen, ref } = usePopover();
  return (
    <>
      <div className="relative" ref={ref}>
        <button type="button" aria-haspopup="dialog" aria-expanded={open} onClick={() => setOpen((o) => !o)}
          title="Other periods: Last month, This FY, This year, All time, or From and To dates"
          className={cn(PILL, 'bg-surface text-ink-2 shadow-[inset_0_0_0_1px_var(--color-line)] hover:bg-tile')}>
          <Calendar size={14} strokeWidth={2} aria-hidden="true" />{menuLabel}
          <ChevronDown size={13} strokeWidth={2} aria-hidden="true" className={cn('chevron-turn', open && 'rotate-180')} />
        </button>
        {open && (
          <div role="dialog" aria-label="Period" className={cn(MENU, 'left-0 w-[264px]')}>
            {presets.map((p) => (
              <button data-card key={p.id} type="button" aria-pressed={p.id === preset}
                onClick={() => { onPreset(p.id); setOpen(false); }}
                className={cn('flex w-full items-center rounded-[10px] px-2.5 py-[9px] text-left font-tight text-[13px] font-semibold text-ink transition-colors duration-(--dur-press) hover:bg-tile',
                  p.id === preset && 'bg-tile')}>
                {p.label}
              </button>
            ))}
            <div className="mx-2 my-1.5 h-px bg-sep" />
            <p className="px-2.5 pt-1 pb-1.5 font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">Custom dates</p>
            <div className="grid grid-cols-[auto_1fr] items-center gap-x-2 gap-y-1.5 px-2.5 pb-2 text-[12.5px] text-body">
              <span>From</span><DateField label="From" value={range.from} onChange={onFrom} />
              <span>To</span><DateField label="To" value={range.to} onChange={onTo} />
            </div>
          </div>
        )}
      </div>
      <div className="inline-flex h-[36px] items-center rounded-pill bg-well px-[3px]">
        <button type="button" aria-label="Previous month" title="Previous month" onClick={() => onStep(-1)}
          className="m-press grid h-[30px] w-[30px] place-items-center rounded-full text-ink-2 hover:bg-surface">
          <ChevronLeft size={15} strokeWidth={2} aria-hidden="true" />
        </button>
        <span className="min-w-[124px] px-1 text-center font-tight text-[13.5px] font-semibold tabular-nums text-ink" aria-live="polite">{stepLabel}</span>
        <button type="button" aria-label="Next month" title="Next month" onClick={() => onStep(1)}
          className="m-press grid h-[30px] w-[30px] place-items-center rounded-full text-ink-2 hover:bg-surface">
          <ChevronRight size={15} strokeWidth={2} aria-hidden="true" />
        </button>
      </div>
    </>
  );
}

/* ── Download: the whole return ───────────────────────────────────────────── */
export function DownloadMenu({ onExcel, onJSON }) {
  const { open, setOpen, ref } = usePopover();
  const item = (Icon, title, sub, run) => (
    <button data-card type="button" role="menuitem" onClick={() => { setOpen(false); run(); }}
      className="flex w-full gap-2.5 rounded-[10px] px-2.5 py-[9px] text-left transition-colors duration-(--dur-press) hover:bg-tile">
      <Icon size={16} strokeWidth={1.8} className="mt-0.5 shrink-0 text-ink-2" aria-hidden="true" />
      <span><b className="block font-tight text-[13.5px] font-semibold text-ink">{title}</b><small className="text-[12px] text-mute">{sub}</small></span>
    </button>
  );
  return (
    <div className="relative" ref={ref}>
      <button type="button" aria-haspopup="menu" aria-expanded={open} onClick={() => setOpen((o) => !o)}
        className={cn(PILL, 'bg-ink text-white hover:bg-[#2A2F35]')}>
        <Download size={15} strokeWidth={2} aria-hidden="true" />Download
        <ChevronDown size={13} strokeWidth={2} aria-hidden="true" className={cn('chevron-turn', open && 'rotate-180')} />
      </button>
      {open && (
        <div role="menu" className={cn(MENU, 'right-0 w-[300px]')}>
          <p className="px-2.5 pt-2 pb-1 font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">The whole return</p>
          {item(FileSpreadsheet, 'Excel summary', 'For the GST offline tool', onExcel)}
          {item(FileCode2, 'Portal JSON', 'Upload on the GST portal', onJSON)}
          <div className="mx-2 my-1.5 h-px bg-sep" />
          <div className="flex gap-2.5 px-2.5 py-[9px]">
            <FileText size={16} strokeWidth={1.8} className="mt-0.5 shrink-0 text-ink-2" aria-hidden="true" />
            <span><b className="block font-tight text-[13.5px] font-semibold text-ink">One section only</b>
              <small className="text-[12px] text-mute">Excel, PDF / Print or CSV: use Export on that section</small></span>
          </div>
        </div>
      )}
    </div>
  );
}

/* ── The sum at the top, with the status list beside it ───────────────────── */
export function Hero({ label, sum, status, loading }) {
  const fig = (v, cls) => (loading ? <Skel /> : <b className={cn('font-tight text-[18px] font-semibold tabular-nums tracking-[-0.01em]', cls)}>{money(v)}</b>);
  return (
    <section className="m-rise grid grid-cols-1 gap-6 rounded-2xl bg-tile px-5 py-5 sm:px-[26px] sm:py-[22px] lg:grid-cols-[1fr_360px] lg:gap-8" style={{ '--i': 0 }}
      aria-label="Net tax to pay">
      <div className="min-w-0">
        <span className="text-[14px] font-medium text-body">{label}</span>
        {loading
          ? <span className="mt-2 block"><Skel w="w-48" h="h-10" /></span>
          : <span className="mt-1.5 block font-tight text-[36px] font-bold leading-[1.05] tracking-[-0.035em] tabular-nums text-ink sm:text-[44px]">{money(sum.net)}</span>}
        <div className="mt-5 flex flex-wrap items-end gap-x-4 gap-y-2">
          <div><small className="mb-0.5 block text-[12.5px] text-body">Tax on your sales</small>{fig(sum.tax, 'text-ink')}</div>
          <span className="pb-px font-tight text-[20px] font-medium text-mute" aria-hidden="true">−</span>
          <div><small className="mb-0.5 block text-[12.5px] text-body">Tax already paid on purchases (ITC)</small>{fig(sum.itc, 'text-good-text')}</div>
          <span className="pb-px font-tight text-[20px] font-medium text-mute" aria-hidden="true">=</span>
          <div><small className="mb-0.5 block text-[12.5px] text-body">Net tax to pay</small>{fig(sum.net, 'text-ink')}</div>
        </div>
      </div>
      <dl className="flex flex-col justify-center border-line lg:border-l lg:pl-[26px]">
        {status.map((r, i) => (
          <div key={r.label} className={cn('flex items-baseline justify-between gap-3 py-2 text-[13px]', i > 0 && 'border-t border-line', r.amber ? 'text-[#8A5A00]' : 'text-body')}>
            <dt>{r.label}</dt>
            <dd className={cn('text-right font-tight text-[13.5px] font-semibold tabular-nums', r.amber ? 'text-[#8A5A00]' : 'text-ink')}>
              {loading && r.loads ? <Skel w="w-16" h="h-4" /> : r.value}
              {!loading && r.action && (
                <> · <button type="button" onClick={r.action.run} className="whitespace-nowrap font-tight text-[12.5px] font-semibold text-amber-text">{r.action.label}</button></>
              )}
            </dd>
          </div>
        ))}
      </dl>
    </section>
  );
}

/* ── A section row that opens in place ────────────────────────────────────── */
function exportsFor(tab, { title, letterhead }) {
  const cols = exportColumns(tab);
  const fname = safeFilename(`${tab.label}_${todayISOInAppTZ()}`);
  return {
    csv: () => exportToCSV({ filename: fname, columns: cols, data: tab.data || [], totals: tab.totals || null }),
    excel: () => exportExcel({ filename: fname, sheets: [{
      name: tab.label,
      columns: cols.map((c) => ({ key: c.key, label: c.label || c.key, width: c.width ? c.width / 8 : undefined })),
      rows: (tab.data || []).map((r) => { const o = {}; cols.forEach((c) => { o[c.key] = fmtCell(c, r[c.key]); }); return o; }),
      total: tab.totals || null,
    }] }),
    pdf: () => printReport({ html: tableHtml(tab), title: `${title} — ${tab.label}`, subtitle: '', letterhead }),
  };
}

export function SectionRow({ id, title, no, desc, fig, open, onToggle, loading, tab, bar, before, after, exportCtx }) {
  const panelId = `gstr3b-sec-${id}`;
  const ex = exportsFor(tab, exportCtx);
  return (
    <div className="border-b border-sep">
      <button type="button" id={`${panelId}-btn`} aria-expanded={open} aria-controls={panelId} onClick={onToggle}
        className="grid w-full grid-cols-[24px_1fr_auto] items-center gap-3 px-1 py-[13px] text-left transition-colors duration-(--dur-press) hover:bg-tile focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-amber">
        <span className={cn('grid place-items-center', open ? 'text-ink' : 'text-mute')} aria-hidden="true"><Chevron open={open} size={16} /></span>
        <span className="min-w-0">
          <b className="font-tight text-[15px] font-semibold text-ink">{title}</b>
          <span className="ml-2 font-tight text-[11px] font-semibold tracking-[0.02em] text-mute">{no}</span>
          <small className="mt-px block text-[12.5px] text-body">{desc}</small>
        </span>
        <span className="text-right">
          {loading || fig.fig === null
            ? <Skel w="w-20" h="h-5" />
            : <b className={cn('block font-tight text-[16px] font-semibold tabular-nums tracking-[-0.01em]', fig.good ? 'text-good-text' : fig.bad ? 'text-bad-text' : 'text-ink')}>{paren(fig.fig)}</b>}
          <small className="block text-[12px] tabular-nums text-mute">{fig.sub}</small>
        </span>
      </button>
      {open && (
        <div id={panelId} role="region" aria-labelledby={`${panelId}-btn`} className="m-rise pt-0.5 pr-1 pb-5 pl-1 sm:pl-10">
          {before || null}
          <div className="mb-2 flex flex-wrap items-center justify-between gap-2">
            <small className="text-[12.5px] text-mute">{bar}</small>
            <ExportMenu tone="ghost" onExcel={ex.excel} onPDF={ex.pdf} onCSV={ex.csv} />
          </div>
          <div className="min-w-0 rounded-xl border border-line">
            <ReportTable columns={tab.columns || []} data={tab.data || []} loading={loading} totalsRow={tab.totals || null} />
          </div>
          {after || null}
        </div>
      )}
    </div>
  );
}

/** A group of section rows under its eyebrow. */
export const SectionGroup = ({ title, note, i = 1, children }) => (
  <section className="m-rise mt-6" style={{ '--i': i }} aria-label={title}>
    <div className="flex flex-wrap justify-between gap-2 border-b border-line px-1 pb-2">
      <h2 className="font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">{title}</h2>
      <em className="text-[12px] font-medium not-italic text-mute">{note}</em>
    </div>
    {children}
  </section>
);
