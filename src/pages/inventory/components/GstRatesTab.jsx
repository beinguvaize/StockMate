import React, { useEffect, useMemo, useRef, useState } from 'react';
import { Search, X, Check, Minus, Pencil } from 'lucide-react';
import { FilterPills } from '../../../components/ui/Tabs';
import { Eyebrow } from '../../../components/ui/FigureStrip';
import { Button } from '../../../components/ui/button';
import Dialog from '../../../components/ui/Dialog';
import { RowMenu, MenuItem } from '../../../components/ui/RowMenu';
import { cn } from '../../../lib/utils';
import {
  GST_PRESET_RATES, hasNoGstRate, gstRateOf, parseGstRate, gstLabel, filterGstRows, gstStrip,
  categoryCounts, toggleTick, headerTick, toggleTickShown, tickedProducts,
  gstSavePlan, runGstPlanThenReread, rereadReason, stillTicked, failureHeading,
} from '../../../lib/inventoryView';
import { ProductAvatar, CheckBox, Notice, PillSelect } from './parts';

/**
 * Set GST rates (approved gstrates-01…05).
 *
 * Tick products, pick a rate in the bar, confirm, and each ticked product is
 * saved through the product update path (`onWrite(product, { taxRate })`,
 * which is useInventory.updateProduct), one at a time. There is no bulk
 * product RPC. Every product that did not certainly save stays ticked with
 * the real reason; a dropped connection is "not confirmed", never "Not saved",
 * and offers a re-read.
 *
 * The drawing's separate "0% exempt" state is not built: products are created
 * at 0%, so the data cannot tell "exempt on purpose" from "never set". Both are
 * one state here, labelled "Not set or 0%" (see lib/inventoryView).
 */
const plural = (n, one, many) => (n === 1 ? one : many);
const inr = (n) => Number(n || 0).toLocaleString('en-IN');
const money2 = (cur, n) => `${cur}${Number(n || 0).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}`;

const GstRatesTab = ({
  products = [], categories = [], canEdit = false, onWrite, onRefresh, onEdit,
  queuedIsReal = false, currencySymbol = '₹',
}) => {
  const [query, setQuery] = useState('');
  const [category, setCategory] = useState('');
  const [show, setShow] = useState('UNSET');           // UNSET | ALL
  const [selected, setSelected] = useState(() => new Set());
  const [choice, setChoice] = useState(null);           // '0' | '5' | … | 'CUSTOM' | null
  const [custom, setCustom] = useState('');
  const [confirming, setConfirming] = useState(false);
  const [saving, setSaving] = useState(null);           // { done, total } while a run is going
  const [result, setResult] = useState(null);           // the last run (runGstPlan), shown until dismissed
  const [rowState, setRowState] = useState({});         // id -> { state, rate, reason } from runs on this visit
  const [keep, setKeep] = useState(() => new Set());    // rows set just now stay listed until the tab is left
  const [rereadError, setRereadError] = useState(null); // the one re-read after a run failed: its reason
  const [checking, setChecking] = useState(false);
  const searchRef = useRef(null);
  // Set by Stop, or by leaving the tab mid-run: the rest are not written, and
  // the run still ends with its one re-read.
  const stopRef = useRef(false);
  useEffect(() => () => { stopRef.current = true; }, []);

  // "/" jumps to search unless the user is typing in a field.
  useEffect(() => {
    const onKey = (e) => {
      if (e.key !== '/' || e.metaKey || e.ctrlKey || e.altKey) return;
      const tag = e.target?.tagName;
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT' || e.target?.isContentEditable) return;
      if (!searchRef.current) return;
      e.preventDefault();
      searchRef.current.focus();
    };
    document.addEventListener('keydown', onKey);
    return () => document.removeEventListener('keydown', onKey);
  }, []);

  const strip = useMemo(() => gstStrip(products), [products]);
  const rows = useMemo(() => filterGstRows(products, { query, category, show, keep }), [products, query, category, show, keep]);
  const ticked = useMemo(() => tickedProducts(products, selected), [products, selected]);
  const head = headerTick(selected, rows);
  const rowCats = useMemo(() => new Set(rows.map((p) => p.category || 'Uncategorised')).size, [rows]);

  const rate = choice === 'CUSTOM' ? parseGstRate(custom) : parseGstRate(choice);
  const customBad = choice === 'CUSTOM' && custom !== '' && rate === null;
  const n = ticked.length;
  const plan = gstSavePlan(ticked, rate);
  const busy = !!saving;

  const run = async (planToRun) => {
    if (!canEdit || busy || !planToRun || !onWrite) return;
    stopRef.current = false;
    setRereadError(null);
    setSaving({ done: 0, total: planToRun.items.length });
    let done = 0;
    // Each write skips the update path's own re-read; the run re-reads once.
    const out = await runGstPlanThenReread(planToRun, async (product, patch) => {
      const res = await onWrite(product, patch, { refresh: false });
      done += 1;
      setSaving({ done, total: planToRun.items.length });
      return res;
    }, onRefresh, { queuedIsReal, shouldStop: () => stopRef.current });
    setRereadError(out.rereadError ? rereadReason(out.rereadError) : null);
    setRowState((prev) => {
      const next = { ...prev };
      out.saved.forEach((p) => { next[p.id] = { state: 'saved', rate: out.rate }; });
      out.queued.forEach((p) => { next[p.id] = { state: 'queued', rate: out.rate }; });
      out.rejected.forEach((f) => { next[f.item.id] = { state: 'rejected', reason: f.reason }; });
      out.unconfirmed.forEach((f) => { next[f.item.id] = { state: 'unconfirmed', reason: f.reason }; });
      return next;
    });
    setKeep((prev) => new Set([...prev, ...planToRun.items.map((i) => i.product.id)]));
    setSelected(stillTicked(out));
    setResult(out);
    setSaving(null);
    setConfirming(false);
  };

  const checkAgain = async () => {
    if (!onRefresh || checking) return;
    setChecking(true);
    try {
      const r = await onRefresh();
      setRereadError(r?.error ? rereadReason(r.error) : null);
    } catch (err) {
      setRereadError(rereadReason(err));
    } finally {
      setChecking(false);
    }
  };

  const failedItems = result
    ? [...result.rejected, ...result.unconfirmed, ...(result.notTried || []).map((item) => ({ item, reason: 'Not tried: the run was stopped before this product.' }))]
    : [];
  const retry = () => {
    if (!result) return;
    const ids = new Set(failedItems.map((f) => f.item.id));
    // The newest copy of each product: the patch is the rate alone, so a
    // product changed elsewhere since the list loaded is simply set again.
    run(gstSavePlan(products.filter((p) => ids.has(p.id)), result.rate));
  };

  const clearFilters = () => { setQuery(''); setCategory(''); setShow('ALL'); };
  const showResult = !!result && (result.saved.length + result.queued.length + failedItems.length) > 0;

  return (
    <div className="flex flex-col">
      {/* Strip (gstrates-01). Two figures, not the drawn three: see the note above. */}
      <div className="m-rise mb-5 grid grid-cols-2 gap-y-3 md:grid-cols-3" style={{ '--i': 1 }}>
        <button type="button" onClick={() => setShow('UNSET')} aria-pressed={show === 'UNSET'} data-card
          className="m-press relative min-w-0 rounded-xl py-0.5 pr-[22px] text-left hover:bg-tile">
          <Eyebrow>Not set or 0%</Eyebrow>
          <b data-testid="gst-unset-count"
            className={cn('mt-1.5 mb-1 block font-tight text-[24px] font-semibold leading-[1.15] tracking-[-0.02em] tabular-nums',
              strip.unset > 0 ? 'text-amber-text' : 'text-good-text')}>
            {inr(strip.unset)}
          </b>
          <small className="block text-[12.5px] text-body sm:whitespace-nowrap">
            {strip.unset > 0 ? 'products have no rate above 0% · purchases prefill 0%' : 'every product has a rate above 0%'}
          </small>
        </button>
        <div className="min-w-0 border-l border-sep px-[22px] py-0.5">
          <Eyebrow>Rate set</Eyebrow>
          <b className="mt-1.5 mb-1 block font-tight text-[24px] font-semibold leading-[1.15] tracking-[-0.02em] tabular-nums text-ink">{inr(strip.set)}</b>
          <div className="mt-0.5 flex flex-wrap gap-x-2.5 font-tight text-[12px] font-semibold text-ink-2 tabular-nums">
            {strip.mix.map((m) => (
              <span key={m.rate} className="whitespace-nowrap"><em className="mr-[3px] not-italic font-medium text-mute">{m.rate}%</em>{inr(m.count)}</span>
            ))}
            {strip.other > 0 && (
              <span className="whitespace-nowrap"><em className="mr-[3px] not-italic font-medium text-mute">Other</em>{inr(strip.other)}</span>
            )}
          </div>
        </div>
      </div>

      {rereadError && (
        <div role="status" className="m-rise mb-3 flex flex-wrap items-center gap-x-3 gap-y-1 rounded-xl bg-amber-soft px-3.5 py-[11px] text-[12.5px] text-amber-text">
          <span className="min-w-0 flex-1">
            <b className="font-tight font-semibold">The list could not be refreshed.</b>{' '}
            The saves above stand as reported; the rates on screen may be out of date. {rereadError}
          </span>
          <button type="button" onClick={checkAgain} disabled={checking}
            className="font-tight text-[12.5px] font-semibold underline underline-offset-2 disabled:opacity-50">{checking ? 'Checking…' : 'Check again'}</button>
        </div>
      )}

      {!canEdit && (
        <Notice tone="n" className="m-rise mb-3">You can see the rates. Changing a rate needs permission to edit products.</Notice>
      )}

      {/* The result of a run (gstrates-04), the bulk bar while rows are ticked (-02), or the tools (-01). */}
      {showResult ? (
        <ResultPanel result={result} failedItems={failedItems} busy={busy}
          onRetry={retry} onReread={onRefresh ? checkAgain : null} onDismiss={() => setResult(null)} />
      ) : canEdit && n > 0 ? (
        <div className="m-rise mb-3 flex flex-wrap items-center gap-3 rounded-[14px] bg-ink py-2.5 pr-3 pl-[18px] text-white shadow-[0_16px_34px_-18px_rgba(17,20,24,0.6)]">
          <b className="font-tight text-[13.5px] font-semibold tabular-nums">{inr(n)} selected</b>
          <button type="button" onClick={() => setSelected(new Set())}
            className="text-[12.5px] text-white/70 underline underline-offset-2 hover:text-white">Clear</button>
          <span className="ml-2.5 text-[12.5px] font-medium text-white/60">Set GST to</span>
          <div role="radiogroup" aria-label="GST rate" className="inline-flex flex-wrap gap-[3px] rounded-pill bg-white/[0.08] p-[3px]">
            {[...GST_PRESET_RATES.map(String), 'CUSTOM'].map((k) => {
              const active = choice === k;
              return (
                <button key={k} type="button" role="radio" aria-checked={active} onClick={() => setChoice(k)}
                  className={cn('whitespace-nowrap rounded-pill px-3 py-1.5 font-tight text-[12.5px] font-semibold tabular-nums transition-colors duration-(--dur-press)',
                    active ? 'bg-surface text-ink' : 'text-white/80 hover:text-white')}>
                  {k === 'CUSTOM' ? 'Custom' : `${k}%`}
                </button>
              );
            })}
          </div>
          {choice === 'CUSTOM' && (
            <label className="inline-flex items-center gap-1.5">
              <input type="number" step="0.01" min="0" max="100" inputMode="decimal" autoFocus
                aria-label="Custom GST rate, %" aria-invalid={customBad || undefined}
                value={custom} onChange={(e) => setCustom(e.target.value)} placeholder="3"
                className={cn('h-8 w-[72px] rounded-pill bg-white/10 px-3 text-right font-tight text-[13px] font-semibold text-white outline-none placeholder:text-white/40 focus:shadow-[inset_0_0_0_2px_#fff]',
                  customBad && 'shadow-[inset_0_0_0_2px_#FCA5A5]')} />
              <span className="text-[12.5px] text-white/60">{customBad ? '0 to 100' : '%'}</span>
            </label>
          )}
          <span className="flex-1" />
          <Button size="xs" className="h-8 px-4" disabled={!plan || busy} onClick={() => setConfirming(true)}>
            {rate === null ? 'Pick a rate' : `Apply ${gstLabel(rate)} to ${inr(n)}`}
          </Button>
        </div>
      ) : (
        <div className="m-rise mb-3 flex flex-wrap items-center gap-2.5" style={{ '--i': 2 }}>
          <FilterPills ariaLabel="Show" value={show} onChange={setShow}
            items={[
              { key: 'UNSET', label: 'Not set or 0%', count: inr(strip.unset) },
              { key: 'ALL', label: 'All', count: inr(strip.total) },
            ]} />
          <div className="relative w-full sm:w-[280px]">
            <Search className="pointer-events-none absolute left-3.5 top-1/2 -translate-y-1/2 text-mute" size={16} />
            <input ref={searchRef} type="text" value={query} aria-label="Search name, SKU or barcode"
              onChange={(e) => setQuery(e.target.value)}
              onKeyDown={(e) => { if (e.key === 'Escape' && query) { e.stopPropagation(); setQuery(''); } }}
              placeholder="Search name, SKU or barcode"
              className="h-9 w-full rounded-pill bg-well pl-10 pr-10 text-[13px] text-ink outline-none placeholder:text-mute focus:shadow-[inset_0_0_0_2px_var(--color-ink)]" />
            {query ? (
              <button type="button" onClick={() => setQuery('')} aria-label="Clear search"
                className="absolute right-3 top-1/2 -translate-y-1/2 text-mute hover:text-ink"><X size={14} /></button>
            ) : (
              <span aria-hidden="true" className="pointer-events-none absolute right-3 top-1/2 -translate-y-1/2 rounded-[5px] bg-surface px-1.5 py-px font-tight text-[11px] font-semibold text-mute shadow-[0_0_0_1px_rgba(17,20,24,0.08)]">/</span>
            )}
          </div>
          <PillSelect label="Category" value={category} onChange={setCategory}
            options={[{ value: '', label: 'All' }, ...categories.map((c) => ({ value: c, label: c }))]} />
          <div className="ml-auto hidden items-center gap-2.5 whitespace-nowrap text-[12px] text-mute lg:flex">
            <RateChip kind="ns" small />no rate chosen, or 0%
          </div>
        </div>
      )}

      {/* Table, or the empty states (gstrates-05). */}
      {strip.total === 0 ? (
        <EmptyBox title="No products yet" body="Products you add show up here with their GST rate." />
      ) : rows.length === 0 && show === 'UNSET' && strip.unset === 0 && !query && !category ? (
        <EmptyBox done title="Every product has a GST rate"
          body={`All ${inr(strip.total)} products have a rate above 0%. Purchases and sales now prefill it. A new product starts at 0%, so give it a rate when you add it.`}
          action={<Button variant="secondary" onClick={() => setShow('ALL')}>Show all {inr(strip.total)} products</Button>} />
      ) : rows.length === 0 ? (
        <EmptyBox title="No products match" body="Nothing fits the current search and filters."
          action={<Button variant="secondary" onClick={clearFilters}>Clear filters</Button>} />
      ) : (
        <div className="m-rise relative w-full overflow-x-auto" style={{ '--i': 4 }}>
          <table className="w-full border-collapse text-[13.5px] text-ink">
            <thead>
              <tr>
                {canEdit && (
                  <th className="w-[34px] border-b border-line py-2.5 pl-3.5 pr-0">
                    <CheckBox checked={head === 'all'} partial={head === 'some'}
                      onChange={() => setSelected((s) => toggleTickShown(s, rows))}
                      label={head === 'all' ? 'Untick all shown' : 'Tick all shown'} />
                  </th>
                )}
                <Th className="w-full min-w-[220px]">Product</Th>
                <Th className="w-[200px] min-w-[160px]">Category<span className="ml-1 text-amber" aria-label="sorted">↑</span></Th>
                <Th className="w-[120px] min-w-[110px] text-right">Sell price</Th>
                <Th className="w-[330px] min-w-[280px] pl-7">GST rate</Th>
                <th className="w-11 border-b border-line"><span className="sr-only">Actions</span></th>
              </tr>
            </thead>
            <tbody>
              {rows.map((p) => {
                const on = selected.has(p.id);
                const st = rowState[p.id];
                const failed = st && (st.state === 'rejected' || st.state === 'unconfirmed');
                const td = cn('px-3.5 py-2.5 align-middle tabular-nums border-b border-sep transition-colors duration-(--dur-press)',
                  failed ? 'bg-[#FFF7F7]' : on ? 'bg-amber-soft' : st ? 'bg-[#FBFEFC]' : 'group-hover/row:bg-tile');
                return (
                  <tr key={p.id} data-state={st?.state}
                    onClick={canEdit && !busy ? () => setSelected((s) => toggleTick(s, p.id)) : undefined}
                    className={cn('group/row', canEdit && 'cursor-pointer')}>
                    {canEdit && (
                      <td className={cn(td, 'w-[34px] pr-0')}>
                        <CheckBox checked={on} onChange={() => setSelected((s) => toggleTick(s, p.id))} label={`Tick ${p.name}`} />
                      </td>
                    )}
                    <td className={cn(td, 'max-w-0 w-full')}>
                      <div className="flex min-w-0 items-center gap-[11px]">
                        <ProductAvatar product={p} />
                        <div className="min-w-0">
                          <b className="block truncate font-tight text-[13.5px] font-semibold">{p.name}</b>
                          {p.sku && <small className="block truncate font-tight text-[11.5px] font-medium text-mute">{p.sku}</small>}
                        </div>
                      </div>
                    </td>
                    <td className={cn(td, 'text-[13px] text-body whitespace-nowrap')}>{p.category || 'Uncategorised'}</td>
                    <td className={cn(td, 'text-right font-tight font-semibold whitespace-nowrap')}>{money2(currencySymbol, p.sellingPrice)}</td>
                    <td className={cn(td, 'pl-7')}>
                      {st?.state === 'saved' ? (
                        <RateChip kind="ok">{gstLabel(st.rate)} · saved</RateChip>
                      ) : st?.state === 'queued' ? (
                        <RateChip kind="q">{gstLabel(st.rate)} · sends at the next sync</RateChip>
                      ) : (
                        <RateChip kind={hasNoGstRate(p) ? 'ns' : 'rt'}>{hasNoGstRate(p) ? null : gstLabel(gstRateOf(p))}</RateChip>
                      )}
                      {failed && (
                        <span className="mt-1 block font-tight text-[11.5px] font-medium text-bad-text">
                          {st.state === 'rejected' ? `Not saved · ${st.reason}` : `Not confirmed, may have saved · ${st.reason}`}
                        </span>
                      )}
                    </td>
                    <td className={cn(td, 'w-11 text-right')} onClick={(e) => e.stopPropagation()}>
                      {onEdit && (
                        <RowMenu label={`Actions for ${p.name}`} width={196}>
                          {(close) => <MenuItem icon={Pencil} onClick={() => { close(); onEdit(p); }}>Edit product</MenuItem>}
                        </RowMenu>
                      )}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}

      {strip.total > 0 && (
        <div className="m-rise flex flex-wrap items-center justify-between gap-3 px-1 pt-3.5 text-[13px] text-body" style={{ '--i': 5 }}>
          <span className="tabular-nums">
            {rows.length === 0 && show === 'UNSET' && strip.unset === 0
              ? 'No products without a rate'
              : `Showing ${inr(rows.length)} ${plural(rows.length, 'product', 'products')}${show === 'UNSET' ? ' not set or at 0%' : ''} · ${rowCats} ${plural(rowCats, 'category', 'categories')}`}
          </span>
          <span className="hidden text-[12px] text-mute sm:inline">
            {rows.length === 0 && show === 'UNSET' && strip.unset === 0
              ? 'Use All to change a rate that is already set'
              : keep.size > 0 ? 'Rows set just now stay in view until you leave this tab'
              : canEdit ? 'Tick rows, pick a rate, apply · press / to search' : 'Press / to search'}
          </span>
        </div>
      )}

      {confirming && plan && (
        <ConfirmDialog plan={plan} saving={saving} onClose={() => { if (!busy) setConfirming(false); }}
          onStop={() => { stopRef.current = true; }} onConfirm={() => run(plan)} />
      )}
    </div>
  );
};

const Th = ({ className, children }) => (
  <th className={cn('border-b border-line px-3.5 py-2.5 text-left align-middle font-tight text-[12px] font-semibold text-mute whitespace-nowrap', className)}>{children}</th>
);

/** The rate chips (gstrates.css .gst): Not set dashed amber, a rate outlined, saved green. */
function RateChip({ kind, small = false, children }) {
  const base = cn('inline-flex items-center gap-[5px] whitespace-nowrap rounded-pill font-tight font-semibold leading-none tabular-nums',
    small ? 'px-2 py-[3px] text-[11px]' : 'px-2.5 py-[5px] text-[12px]');
  if (kind === 'ns') {
    return (
      <span className={cn(base, 'border border-dashed border-[#E5A85A] bg-surface text-amber-text', small ? 'px-[7px] py-[2px]' : 'px-[9px] py-1')}>
        <i className="block h-1.5 w-1.5 rounded-full bg-amber" aria-hidden="true" />Not set
      </span>
    );
  }
  if (kind === 'ok') return <span className={cn(base, 'bg-good-soft text-good-text')}><Check size={11} strokeWidth={3} aria-hidden="true" />{children}</span>;
  if (kind === 'q') return <span className={cn(base, 'bg-amber-soft text-amber-text')}>{children}</span>;
  return <span className={cn(base, 'bg-surface text-ink shadow-[inset_0_0_0_1px_var(--color-line)]')}>{children}</span>;
}

function EmptyBox({ title, body, action, done = false }) {
  return (
    <div className={cn('m-rise rounded-[14px] px-5 text-center shadow-[inset_0_0_0_1px_var(--color-line)]', done ? 'py-16' : 'py-[54px]')} style={{ '--i': 4 }}>
      <span className={cn('mx-auto mb-3.5 grid h-[46px] w-[46px] place-items-center rounded-[14px]', done ? 'bg-good-soft text-good-text' : 'bg-tile text-mute')}>
        {done ? <Check size={22} strokeWidth={2.2} /> : <Search size={20} strokeWidth={1.8} />}
      </span>
      <b className="block font-tight text-[15px] font-semibold text-ink">{title}</b>
      <p className="mx-auto mt-1 mb-4 max-w-[52ch] text-[13px] text-body">{body}</p>
      {action}
    </div>
  );
}

/** Confirm (gstrates-03). */
function ConfirmDialog({ plan, saving, onClose, onStop, onConfirm }) {
  const n = plan.items.length;
  const label = gstLabel(plan.rate);
  const cats = categoryCounts(plan.items.map((i) => i.product));
  const products = plural(n, 'product', 'products');
  return (
    <Dialog open onClose={onClose} title={`Set ${label} on ${inr(n)} ${products}?`}
      subtitle={`Every ticked product changes to ${label} GST.`} label="Confirm GST rate"
      footer={(
        <>
          {saving
            ? <Button variant="secondary" onClick={onStop}>Stop</Button>
            : <Button variant="secondary" onClick={onClose}>Cancel</Button>}
          <Button onClick={onConfirm} disabled={!!saving}>
            {saving ? `Saving ${inr(saving.done)} of ${inr(saving.total)}…` : `Set ${label} on ${inr(n)}`}
          </Button>
        </>
      )}>
      <div className="flex flex-wrap gap-1.5">
        {cats.map((c) => (
          <span key={c.category} className="rounded-pill bg-tile px-2.5 py-1 font-tight text-[12px] font-semibold text-ink-2">
            {c.category}<em className="ml-1 not-italic font-medium text-mute tabular-nums">{c.count}</em>
          </span>
        ))}
      </div>
      <div className="mt-3.5 grid gap-2 text-[13px] leading-[1.45]">
        <div className="flex items-start gap-2.5 text-ink-2">
          <Check size={16} strokeWidth={2.2} className="mt-px shrink-0 text-good-text" aria-hidden="true" />
          <span>New sales and purchases of these products use {label} from now on.</span>
        </div>
        <div className="flex items-start gap-2.5 text-body">
          <Minus size={16} strokeWidth={2.2} className="mt-px shrink-0 text-mute" aria-hidden="true" />
          <span>Sale bills already made keep the rate they were made with. Stock and cost are not touched.</span>
        </div>
        <div className="flex items-start gap-2.5 text-body">
          <Minus size={16} strokeWidth={2.2} className="mt-px shrink-0 text-mute" aria-hidden="true" />
          <span>Purchase bills already saved are reprinted, and this month&apos;s input credit on Purchases is counted, at the product&apos;s current rate.</span>
        </div>
        {plan.rate === 0 && (
          <div className="flex items-start gap-2.5 text-body">
            <Minus size={16} strokeWidth={2.2} className="mt-px shrink-0 text-mute" aria-hidden="true" />
            <span>0% is stored the same way as no rate, so these products will still show as Not set.</span>
          </div>
        )}
      </div>
    </Dialog>
  );
}

/** After a run (gstrates-04): what saved, and each product that did not, in its own words. */
function ResultPanel({ result, failedItems, busy, onRetry, onReread, onDismiss }) {
  const label = gstLabel(result.rate);
  const saved = result.saved.length;
  const queued = result.queued.length;
  const failed = failedItems.length;
  const unconfirmed = result.unconfirmed.length;
  const cats = categoryCounts(result.saved).map((c) => `${c.category} ${c.count}`).join(' · ');
  const left = saved > 0 || queued > 0;
  return (
    <div className={cn('m-rise mb-3 grid gap-2.5', left && failed > 0 && 'md:grid-cols-[minmax(0,1fr)_minmax(0,1.5fr)]')} aria-live="polite">
      {left && (
        <div className="flex flex-col gap-2.5">
          {saved > 0 && (
            <div className="flex flex-1 flex-col justify-center rounded-xl bg-good-soft px-3.5 py-[11px] text-good-text">
              <b className="font-tight text-[13px] font-semibold">{inr(saved)} {plural(saved, 'product is', 'products are')} now at {label}</b>
              {cats && <small className="mt-0.5 block text-[12px] opacity-85">{cats}</small>}
              {failed === 0 && (
                <button type="button" onClick={onDismiss} className="mt-1 self-start text-[12px] font-semibold underline underline-offset-2">Dismiss</button>
              )}
            </div>
          )}
          {queued > 0 && (
            <div className="rounded-xl bg-amber-soft px-3.5 py-[11px] text-amber-text">
              <b className="font-tight text-[13px] font-semibold">{inr(queued)} {plural(queued, 'product is', 'products are')} held on this computer</b>
              <small className="mt-0.5 block text-[12px]">They go to the server at the next sync.</small>
              {failed === 0 && saved === 0 && (
                <button type="button" onClick={onDismiss} className="mt-1 text-[12px] font-semibold underline underline-offset-2">Dismiss</button>
              )}
            </div>
          )}
        </div>
      )}
      {failed > 0 && (
        <div role="alert" className="flex items-start gap-3.5 rounded-xl bg-bad-soft px-3.5 py-[11px]">
          <div className="min-w-0 flex-1">
            <b className="mb-1 block font-tight text-[13px] font-semibold text-bad-text">{failureHeading(result)}</b>
            {failedItems.slice(0, 6).map(({ item, reason, error }) => (
              <div key={item.id} className="flex gap-2 py-[3px] text-[12.5px] leading-[1.4] text-[#7f1d1d]">
                <b className="whitespace-nowrap font-semibold">{item.name}</b>
                <span className="min-w-0 break-words">
                  {result.unconfirmed.some((f) => f.item.id === item.id)
                    ? `Couldn't confirm (${String(reason).replace(/\.$/, '')}). It may have saved.`
                    : reason || String(error?.message || error || '')}
                </span>
              </div>
            ))}
            {failed > 6 && <p className="pt-[3px] text-[12px] text-[#7f1d1d]">and {inr(failed - 6)} more, each shown on its row</p>}
          </div>
          <div className="flex shrink-0 flex-col items-end gap-1.5 self-center">
            <Button size="xs" className="h-8 px-4" onClick={onRetry} disabled={busy}>
              {busy ? 'Retrying…' : `Retry ${plural(failed, 'this one', `these ${inr(failed)}`)}`}
            </Button>
            {unconfirmed > 0 && onReread && (
              <button type="button" onClick={onReread} className="font-tight text-[12.5px] font-semibold text-bad-text underline underline-offset-2">Check again</button>
            )}
            <button type="button" onClick={onDismiss} className="font-tight text-[12.5px] font-semibold text-bad-text">Dismiss</button>
          </div>
        </div>
      )}
    </div>
  );
}

export default GstRatesTab;
