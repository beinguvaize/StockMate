import React, { useEffect, useRef } from 'react';
import { Search, ScanBarcode, Plus } from 'lucide-react';
import { Badge } from '../../../../components/ui/badge';
import { formatCurrency, formatShortDateTime, cn } from '../../../../lib/utils';
import Kbd from './Kbd';
import { itemSquare } from './itemSquare';
import { openReportIssue } from '../../../../lib/reportLauncher';

// Only the first rows of the list carry a picture: one more box on every row made
// a long list measurably slower to draw and to search.
export const PICTURE_ROWS = 60;

const secHead = 'font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute';

/**
 * Left pane, first step: search, category chips, top sellers, and the items
 * as one dense table (item, in stock, GST, price). The keyboard cursor row
 * says "Enter add". Out of stock is greyed and cannot be added; low stock
 * carries a chip. List only (owner, 8 Dec: the grid view goes).
 */
export default function ItemPane({
  searchRef, searchTerm, onSearchChange, onSearchKeyDown,
  canCameraScan, onCameraScan,
  categories, categoryFilter, onCategory,
  items, totalItems, stockOf, lowOf, cartQtyOf, flagsOf, qtyText,
  topSellers, showTopSellers, onAdd, cursor, cursorLive, showGst,
}) {
  const listRef = useRef(null);
  // Keep the cursor row in view as the arrows move it.
  useEffect(() => {
    if (cursor < 0 || !listRef.current) return;
    const row = listRef.current.querySelector(`[data-row="${cursor}"]`);
    row?.scrollIntoView?.({ block: 'nearest' });
  }, [cursor]);

  const q = searchTerm.trim();
  return (
    <section className="flex flex-col gap-3 min-h-0 h-full" aria-label="Items">
      <div className="relative shrink-0">
        <Search className="absolute left-4 top-1/2 -translate-y-1/2 text-mute pointer-events-none" size={17} />
        <input
          ref={searchRef}
          type="text"
          data-pos-search
          aria-label="Search item, SKU or scan a barcode"
          aria-keyshortcuts="F2"
          placeholder="Search item, SKU or scan a barcode"
          className="w-full h-[50px] rounded-[14px] bg-well pl-11 pr-24 text-[14.5px] text-ink outline-none placeholder:text-mute transition-shadow duration-(--dur-press) focus:bg-surface focus:shadow-[inset_0_0_0_2px_var(--color-ink)]"
          value={searchTerm}
          onChange={(e) => onSearchChange(e.target.value)}
          onKeyDown={onSearchKeyDown}
          autoComplete="off"
          spellCheck={false}
        />
        <div className="absolute right-2.5 top-1/2 -translate-y-1/2 flex items-center gap-2">
          <Kbd className="ml-0">F2</Kbd>
          {canCameraScan ? (
            <button type="button" onClick={onCameraScan} aria-label="Scan a barcode with the camera" title="Scan with the camera"
              className="m-press grid place-items-center w-8 h-8 rounded-xl bg-surface text-ink-2 shadow-[0_0_0_1px_var(--color-line)] hover:bg-tile">
              <ScanBarcode size={16} />
            </button>
          ) : (
            <span className="grid place-items-center w-8 h-8 rounded-[10px] bg-surface text-mute shadow-[0_0_0_1px_var(--color-line)]" aria-hidden="true">
              <ScanBarcode size={16} />
            </span>
          )}
        </div>
      </div>

      {categories.length > 0 && (
        <div className="flex gap-1.5 shrink-0 overflow-x-auto no-scrollbar" role="group" aria-label="Category">
          {[{ key: 'ALL', label: 'All' }, ...categories.map((c) => ({ key: c, label: c }))].map((c) => (
            <button key={c.key} type="button" aria-pressed={categoryFilter === c.key}
              onClick={() => onCategory(c.key === categoryFilter ? 'ALL' : c.key)}
              className={cn('m-press shrink-0 rounded-pill px-3 py-1.5 font-tight text-[12.5px] font-semibold whitespace-nowrap',
                categoryFilter === c.key ? 'bg-ink text-white' : 'bg-well text-body hover:text-ink')}>
              {c.label}
            </button>
          ))}
        </div>
      )}

      {showTopSellers && topSellers.length > 0 && (
        <div className="shrink-0">
          <div className="flex items-center justify-between mb-2">
            <span className={secHead}>Top sellers this week</span>
            <span className="text-[12px] text-mute">Click to add</span>
          </div>
          <div className="grid grid-cols-2 xl:grid-cols-4 gap-2">
            {topSellers.map((p) => (
              <button key={p.id} type="button" data-card onClick={() => onAdd(p)}
                className="m-press rounded-xl border border-line px-3 py-2 text-left hover:bg-tile min-w-0">
                {/* The square never costs the name a letter: it sits after the text
                    in the markup, and when the two do not fit on one line it wraps
                    out of this fixed height, leaving the card as it was without it. */}
                <span data-testid="pos-top-fit" className="flex h-[43.5px] flex-row-reverse flex-wrap content-start items-center gap-x-2.5 gap-y-3 overflow-hidden">
                  <span className="block min-w-0 flex-[1_1_auto]">
                    <b className="block font-tight text-[13px] font-semibold text-ink truncate">{p.name}</b>
                    <span className="font-tight text-[12.5px] font-medium text-body tabular-nums">{formatCurrency(p.sellingPrice)}</span>
                  </span>
                  {itemSquare(p, 'card')}
                </span>
              </button>
            ))}
          </div>
        </div>
      )}

      <div className="flex items-center justify-between shrink-0">
        <span className={secHead} data-testid="pos-items-count">
          {q ? `${items.length} match${items.length === 1 ? '' : 'es'} for "${q}"` : `All items · ${totalItems}`}
        </span>
      </div>

      <div ref={listRef} className="flex-1 min-h-[160px] overflow-y-auto -mx-1 px-1" role="listbox" aria-label="Items list">
        <table className="w-full border-collapse text-[13.5px]">
          <thead className="sticky top-0 bg-surface z-[1]">
            <tr className="font-tight text-[11.5px] font-semibold text-mute">
              <th className="text-left px-2.5 py-[7px] border-b border-line font-semibold">Item</th>
              <th className="text-right px-2.5 py-[7px] border-b border-line font-semibold w-[96px]">In stock</th>
              {showGst && <th className="text-right px-2.5 py-[7px] border-b border-line font-semibold w-[64px]">GST</th>}
              <th className="text-right px-2.5 py-[7px] border-b border-line font-semibold w-[104px]">Price</th>
              <th className="w-[40px] border-b border-line" aria-label="Add" />
            </tr>
          </thead>
          <tbody>
            {items.map((p, i) => {
              const stock = stockOf(p);
              const isSvc = p.product_type === 'SERVICE';
              const out = !isSvc && stock <= 0;
              const low = !out && !isSvc && lowOf(p, stock);
              const inCart = cartQtyOf(p.id);
              const isCur = i === cursor;
              const flags = flagsOf(p);
              const pictured = i < PICTURE_ROWS;
              /* The square sits after the name box in the markup and wraps below it when
                 the two do not fit, where it is cut off: its negative margin gives its own
                 line no height, so the cell is as tall as main's name box. The name box
                 itself is left alone, so name, code and badges measure and read as before. */
              const withSquare = (nameBox) => (pictured ? (
                <div data-testid="pos-row-fit" className="flex flex-row-reverse flex-wrap content-start items-start gap-x-2 overflow-hidden">
                  {nameBox}
                  {itemSquare(p, 'row', out)}
                </div>
              ) : nameBox);
              return (
                <tr key={p.id} data-row={i} role="option" aria-selected={isCur} aria-disabled={out || undefined}
                  onClick={() => !out && onAdd(p)}
                  className={cn('group', out ? 'cursor-not-allowed' : 'cursor-pointer',
                    isCur ? 'bg-amber-soft' : inCart ? 'bg-[#FFFAF2]' : 'hover:bg-tile')}>
                  <td className={cn('px-2.5 h-11 border-b border-sep', isCur && 'shadow-[inset_3px_0_0_var(--color-amber)]')}>
                    {withSquare(
                      <div className={cn('flex items-center gap-2 min-w-0', pictured && 'min-h-7 flex-[1_1_auto]')}>
                        {inCart > 0 && (
                          <span className="shrink-0 min-w-[20px] h-5 px-1.5 rounded-pill bg-amber text-white text-[11.5px] font-semibold grid place-items-center tabular-nums">{qtyText(p, inCart)}</span>
                        )}
                        <b className={cn('font-tight text-[13.5px] font-semibold truncate', out ? 'text-faint' : 'text-ink')}>{p.name}</b>
                        {p.sku && <small className="text-[12px] text-mute shrink-0 hidden xl:inline">{p.sku}</small>}
                        {flags.expired && <Badge tone="bad">Expired {formatShortDateTime(flags.expired)}</Badge>}
                        {!flags.expired && flags.nearExpiry && <Badge tone="warn">Expires {formatShortDateTime(flags.nearExpiry)}</Badge>}
                        {!out && flags.isLoss && <Badge tone="bad">Below cost</Badge>}
                      </div>,
                    )}
                  </td>
                  <td className="px-2.5 border-b border-sep text-right tabular-nums">
                    {isSvc ? <span className="text-mute">Service</span>
                      : out ? <span className="font-tight text-[11.5px] font-semibold rounded-pill px-2 py-0.5 bg-bad-soft text-bad-text whitespace-nowrap">Out of stock</span>
                      : low ? <span className="font-tight text-[11.5px] font-semibold rounded-pill px-2 py-0.5 bg-amber-soft text-amber-text whitespace-nowrap">{qtyText(p, stock)} left</span>
                      : <span className="text-ink-2">{qtyText(p, stock)}</span>}
                  </td>
                  {showGst && <td className={cn('px-2.5 border-b border-sep text-right tabular-nums', out ? 'text-faint' : 'text-body')}>{Number(p.taxRate) || 0}%</td>}
                  <td className={cn('px-2.5 border-b border-sep text-right font-tight font-semibold tabular-nums whitespace-nowrap', out ? 'text-faint' : flags.isLoss ? 'text-bad-text' : 'text-ink')}>
                    {formatCurrency(p.sellingPrice)}
                  </td>
                  <td className="px-1.5 border-b border-sep text-right">
                    {isCur && cursorLive && !out ? (
                      <span className="font-tight text-[12px] font-semibold text-amber-text whitespace-nowrap">Enter</span>
                    ) : !out ? (
                      <span className="inline-grid place-items-center w-7 h-7 rounded-[9px] bg-well text-ink-2 opacity-60 group-hover:opacity-100" aria-hidden="true"><Plus size={14} /></span>
                    ) : null}
                  </td>
                </tr>
              );
            })}
          </tbody>
        </table>
        {items.length === 0 && (
          <div className="py-10 text-center text-[13px] text-body">
            {q ? <>Nothing matches &quot;{q}&quot;. Press Enter to look the code up, or clear the search.</> : 'No items to sell yet.'}
          </div>
        )}
      </div>

      <div className="shrink-0 flex items-start justify-between gap-4 pt-2.5 border-t border-sep text-[12px] text-body">
      <div className="flex flex-wrap gap-x-4 gap-y-1" aria-hidden="true">
        <span><Kbd className="ml-0 mr-1">↑ ↓</Kbd>move</span>
        <span><Kbd className="ml-0 mr-1">Enter</Kbd>add</span>
        <span><Kbd className="ml-0 mr-1">F2</Kbd>search</span>
        <span><Kbd className="ml-0 mr-1">F3</Kbd>client</span>
        <span><Kbd className="ml-0 mr-1">F6</Kbd>discount</span>
        <span><Kbd className="ml-0 mr-1">F8</Kbd>hold</span>
        <span><Kbd className="ml-0 mr-1">F10</Kbd>payment</span>
      </div>
      {/* The floating Report button is held off this screen (it would sit on
          "Take payment"), so the way in lives here. */}
      <button type="button" onClick={openReportIssue}
        className="shrink-0 text-[12px] text-mute underline-offset-2 hover:text-ink-primary hover:underline">
        Report a problem
      </button>
      </div>
    </section>
  );
}
