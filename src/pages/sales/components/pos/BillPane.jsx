import React, { useEffect, useRef } from 'react';
import { AlertTriangle, ChefHat, ChevronDown, Minus, Plus, ScanBarcode, X } from 'lucide-react';
import { Button } from '../../../../components/ui/button';
import QtyField from '../QtyField';
import { formatCurrency, cn } from '../../../../lib/utils';
import Kbd from './Kbd';
import LockBadge from '../../../../components/planlock/LockBadge';

const secHead = 'font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute';

const timeOf = (ts) => {
  try { return new Date(ts).toLocaleTimeString('en-IN', { hour: '2-digit', minute: '2-digit', hour12: false }); }
  catch { return ''; }
};

/**
 * Right pane: the bill, always on screen. One row per line (name, stepper,
 * total); the selected line opens its price and keys. Totals come in as rows
 * already worked out (posTotals), so the panel shows the figures the save
 * sends. `stage`:
 *   items    lines can be changed
 *   payment  read only ("× 2"), "Go back to change it"
 *   saved    the next bill, already open and empty
 * `shownTotal` is the total to PRINT (stage 3a: the Rust core's when it
 * agrees, lib/rustcore/drive); `total` stays the posTotals figure for the
 * per-guest split. Absent, the total is printed as before.
 */
export default function BillPane({
  stage, cart, lineInfo, selectedUid, onSelect, onStep, onQtyCommit, onPrice, onRemove, onToggleUnit,
  clientPicker, parked, onResume, onRemoveHeld, onHold,
  stores, storeId, onStore, tableLabel, onSendKOT, unsentKOTCount,
  resto, serviceChargePct, onServiceCharge, splitN, onSplit,
  rows, total, shownTotal, note, discount, onDiscount, discountOpen, onDiscountOpen, discountRef, showGst,
  belowCostNames, floorWarn, isOwner, onTakePayment, canPay,
}) {
  const linesRef = useRef(null);
  const editable = stage === 'items';
  const units = cart.reduce((s, l) => s + (Number(lineInfo(l).dispQty) || 0), 0);
  const unitsText = Number.isInteger(units) ? units : Number(units.toFixed(3));

  // Keep the selected line in view (it follows the last added item).
  useEffect(() => {
    if (!selectedUid || !linesRef.current) return;
    const row = linesRef.current.querySelector(`[data-cart-row="${CSS?.escape ? CSS.escape(selectedUid) : selectedUid}"]`);
    row?.scrollIntoView?.({ block: 'nearest' });
  }, [selectedUid, cart.length]);

  const blocked = belowCostNames.length > 0 && !isOwner;

  return (
    <aside className="flex flex-col min-h-0 h-full" aria-label="Bill">
      <div className="flex items-center gap-2 px-[18px] pt-4 pb-2.5 flex-wrap">
        <h3 className="font-tight text-[17px] font-semibold text-ink">Bill</h3>
        <span className="mr-auto text-[13px] text-body tabular-nums" data-testid="pos-bill-count">
          {cart.length === 0 ? 'New bill' : `${cart.length} item${cart.length === 1 ? '' : 's'} · ${unitsText} unit${unitsText === 1 ? '' : 's'}`}
        </span>
        {stores.length > 1 && (
          <label className="relative inline-flex items-center gap-1.5 rounded-pill pl-3 pr-7 py-[5px] font-tight text-[12.5px] font-semibold text-ink-2 shadow-[inset_0_0_0_1px_var(--color-line)] cursor-pointer" title="Store this sale is rung at">
            <em className="not-italic font-medium text-mute">Store</em>
            <select value={storeId} onChange={(e) => onStore(e.target.value)} disabled={!editable}
              className="appearance-none bg-transparent outline-none cursor-pointer max-w-[110px] truncate">
              {stores.map((s) => <option key={s.id} value={s.id}>{s.name}</option>)}
            </select>
            <ChevronDown size={13} className="absolute right-2.5 text-mute pointer-events-none" />
          </label>
        )}
        {editable && tableLabel && cart.length > 0 && (
          <Button variant="dark" size="xs" onClick={onSendKOT} disabled={unsentKOTCount === 0} title="Send to kitchen">
            <ChefHat /> Send KOT{unsentKOTCount > 0 ? ` (${unsentKOTCount})` : ''}
          </Button>
        )}
        {editable && cart.length > 0 && (
          <Button variant="secondary" size="xs" onClick={onHold} aria-keyshortcuts="F8">Hold <Kbd>F8</Kbd></Button>
        )}
      </div>

      {editable && parked.length > 0 && (
        <div className="flex items-center gap-1.5 px-[18px] pb-2.5 overflow-x-auto no-scrollbar">
          <span className={cn(secHead, 'shrink-0 mr-0.5')}>Held · {parked.length}</span>
          {parked.map((p) => (
            <button key={p.id} type="button" onClick={() => onResume(p)} title="Resume this sale"
              className="m-press inline-flex items-center gap-1.5 shrink-0 rounded-pill border border-line bg-tile px-2.5 py-1 font-tight text-[12px] font-semibold text-ink-2 hover:bg-well">
              <span className="tabular-nums text-mute">{timeOf(p.ts)}</span> {p.label}
              <span role="button" aria-label="Remove held sale" title="Remove held sale"
                onClick={(e) => { e.stopPropagation(); onRemoveHeld(p); }}
                className="text-mute hover:text-bad-text"><X size={12} /></span>
            </button>
          ))}
        </div>
      )}

      {clientPicker}

      <div ref={linesRef} className="flex-1 min-h-[120px] overflow-y-auto px-[18px] pt-1" data-testid="pos-bill-lines">
        {cart.map((item) => {
          const info = lineInfo(item);
          const k = info.key;
          const sel = editable && k === selectedUid;
          return (
            <div key={k} data-cart-row={k}
              onClick={() => editable && onSelect(k)}
              className={cn('grid grid-cols-[minmax(0,1fr)_auto_86px] items-center gap-x-2.5 gap-y-1.5 py-[9px] border-t border-sep first:border-t-0',
                editable && 'cursor-pointer',
                info.belowCost ? 'bg-bad-soft -mx-2.5 px-2.5 rounded-xl border-t-transparent'
                  : sel ? 'bg-amber-soft -mx-2.5 px-2.5 rounded-xl border-t-transparent' : '')}>
              <div className="min-w-0">
                <b className="block font-tight text-[13.5px] font-semibold text-ink truncate">{item.name}</b>
                <small className="block text-[12px] text-mute truncate tabular-nums">
                  {formatCurrency(info.dispPrice)} each{info.altUnit ? ` per ${info.altUnit}` : ''}
                  {showGst ? ` · ${Number(item.taxRate) || 0}% GST` : ''}
                  {info.belowCost ? <span className="text-bad-text font-semibold"> · cost {formatCurrency(info.cost)}</span> : null}
                </small>
                {item.modLabel && <div className="text-[12px] font-medium text-amber-text truncate">+ {item.modLabel}</div>}
              </div>
              {editable ? (
                <div onClick={(e) => e.stopPropagation()}>
                  <QtyField value={info.dispQty} unit={info.dispUnit}
                    onStep={(d) => { onSelect(k); onStep(k, d); }} onCommit={(t) => onQtyCommit(k, t)} />
                </div>
              ) : (
                <span className="text-[13px] text-body tabular-nums">× {info.dispQty}</span>
              )}
              <div className="font-tight text-[14px] font-semibold text-ink tabular-nums text-right">{formatCurrency(item.price * item.quantity)}</div>

              {sel && (
                <div className="col-span-3 flex items-center justify-between gap-2 text-[12px] text-body" onClick={(e) => e.stopPropagation()}>
                  <label className="inline-flex items-center gap-1.5">
                    Price
                    <span className="relative">
                      <span className="absolute left-2 top-1/2 -translate-y-1/2 text-mute pointer-events-none">₹</span>
                      <input type="number" min="0" step="0.01" aria-label={`Price of ${item.name}`}
                        value={info.dispPrice}
                        onChange={(e) => onPrice(k, e.target.value)}
                        onKeyDown={(e) => { if (e.key === 'Enter' || e.key === 'Escape') { e.preventDefault(); e.currentTarget.blur(); } }}
                        className={cn('w-[92px] h-7 pl-5 pr-1.5 rounded-lg bg-surface font-tight text-[12.5px] font-medium tabular-nums outline-none',
                          info.belowCost ? 'text-bad-text shadow-[inset_0_0_0_1px_#F5C2C2] focus:shadow-[inset_0_0_0_2px_var(--color-bad)]'
                            : 'text-ink-2 shadow-[inset_0_0_0_1px_#F3D7AE] focus:shadow-[inset_0_0_0_2px_var(--color-ink)]')} />
                    </span>
                  </label>
                  {info.canToggleUnit && (
                    <button type="button" onClick={() => onToggleUnit(k)} className="font-tight font-semibold text-amber-text hover:underline">
                      {info.altUnit ? 'sell by base unit' : `sell by ${info.secondaryUnit}`}
                    </button>
                  )}
                  <span className="ml-auto inline-flex items-center gap-2 whitespace-nowrap">
                    <span aria-hidden="true"><Kbd className="ml-0">+</Kbd> <Kbd className="ml-0">−</Kbd> qty</span>
                    <button type="button" onClick={() => onRemove(k)} className="inline-flex items-center gap-1 font-tight font-semibold text-bad-text hover:underline" aria-keyshortcuts="Delete">
                      Remove <Kbd className="ml-0">Del</Kbd>
                    </button>
                  </span>
                </div>
              )}
              {info.belowCost && !sel && (
                <div className="col-span-3 text-[12px] font-semibold text-bad-text tabular-nums">Min cost: {formatCurrency(info.cost)}</div>
              )}
            </div>
          );
        })}

        {cart.length === 0 && (
          <div className="h-full flex flex-col items-center justify-center gap-1.5 text-center px-8 py-8" data-testid="pos-bill-empty">
            <ScanBarcode size={30} className="text-faint" />
            <b className="mt-1.5 font-tight text-[14.5px] font-semibold text-ink-2">{stage === 'saved' ? 'Next bill is ready' : 'Scan a barcode or type to search'}</b>
            <span className="text-[12.5px] text-mute">
              {stage === 'saved' ? 'Scan or type to start it. That also closes this screen.' : 'Items you add appear here. The search box is ready.'}
            </span>
          </div>
        )}
      </div>

      <div className="px-[18px] pt-3 pb-4 border-t border-line flex flex-col gap-2.5 mt-auto">
        {editable && resto && (
          <div className="flex items-center gap-2">
            <span className={cn(secHead, 'w-14')}>Service</span>
            <div className="flex gap-1 flex-1">
              {[0, 5, 10].map((pct) => (
                <button key={pct} type="button" onClick={() => onServiceCharge(pct)} aria-pressed={Number(serviceChargePct) === pct}
                  className={cn('m-press flex-1 px-2 py-1.5 rounded-pill font-tight text-[12.5px] font-semibold',
                    Number(serviceChargePct) === pct ? 'bg-ink text-white' : 'bg-well text-body hover:text-ink')}>
                  {pct === 0 ? 'None' : `${pct}%`}
                </button>
              ))}
            </div>
          </div>
        )}
        {editable && resto && total > 0 && (
          <div className="flex items-center gap-2">
            <span className={cn(secHead, 'w-14')}>Split</span>
            <div className="flex items-center rounded-pill bg-well">
              <button type="button" onClick={() => onSplit(Math.max(1, splitN - 1))} aria-label="Fewer guests" className="m-press grid place-items-center w-7 h-7 rounded-xl text-ink-2 hover:bg-[#E8E8E7]"><Minus size={12} /></button>
              <span className="min-w-[22px] text-center font-tight text-[13px] font-semibold tabular-nums">{splitN}</span>
              <button type="button" onClick={() => onSplit(splitN + 1)} aria-label="More guests" className="m-press grid place-items-center w-7 h-7 rounded-xl text-ink-2 hover:bg-[#E8E8E7]"><Plus size={12} /></button>
            </div>
            {splitN > 1 && (
              <span className="font-tight text-[12.5px] font-semibold text-amber-text ml-auto tabular-nums">
                {formatCurrency(total / splitN)} <span className="text-mute font-normal">per guest</span>
              </span>
            )}
          </div>
        )}

        <div data-testid="pos-totals">
          {editable && cart.length > 0 && (
            <div className="flex items-center justify-between gap-2 py-[3px] text-[13px] text-body">
              <span>Discount</span>
              {discountOpen || Number(discount) > 0 ? (
                <span className="relative w-[120px]">
                  <span className="absolute left-2.5 top-1/2 -translate-y-1/2 text-[12.5px] text-mute pointer-events-none">₹</span>
                  <input ref={discountRef} id="pos-discount" type="number" min="0" inputMode="decimal" placeholder="0"
                    aria-label="Discount, flat amount" aria-keyshortcuts="F6"
                    className="w-full h-8 rounded-[10px] bg-surface pl-6 pr-7 text-right text-[13px] text-ink tabular-nums shadow-[inset_0_0_0_1px_var(--color-line)] outline-none focus:shadow-[inset_0_0_0_2px_var(--color-ink)]"
                    value={discount} onChange={(e) => onDiscount(e.target.value)}
                    onKeyDown={(e) => { if (e.key === 'Enter') { e.preventDefault(); onDiscountOpen(false, true); } }} />
                  <button type="button" onClick={() => { onDiscount(''); onDiscountOpen(false, true); }} aria-label="Clear discount"
                    className="absolute right-2 top-1/2 -translate-y-1/2 text-mute hover:text-bad-text"><X size={13} /></button>
                </span>
              ) : (
                <button type="button" onClick={() => onDiscountOpen(true)} className="font-tight text-[13px] font-semibold text-amber-text hover:underline" aria-keyshortcuts="F6">
                  Add <Kbd>F6</Kbd>
                </button>
              )}
            </div>
          )}
          {cart.length > 0 && rows.filter((r) => !(editable && r.key === 'discount')).map((r) => (
            <div key={r.key} className="flex justify-between py-[3px] text-[13px] text-body" data-row={r.key}>
              <span>{r.label}</span>
              <span className={cn('font-tight font-medium tabular-nums', r.sign === '-' ? 'text-bad-text' : 'text-ink-2')}>
                {r.sign === '-' ? '−' : ''}{formatCurrency(r.amount)}
              </span>
            </div>
          ))}
          <div className="flex justify-between items-baseline mt-1.5 pt-2.5 border-t border-sep font-tight font-semibold text-ink">
            <span className="text-[15px]">Total</span>
            <span className="text-[28px] tracking-[-0.02em] tabular-nums" data-testid="pos-total">{formatCurrency(shownTotal ?? total)}</span>
          </div>
          {cart.length > 0 && <p className="mt-0.5 text-[12px] text-mute">{note}</p>}
        </div>

        {editable && belowCostNames.length > 0 && (
          <div className="flex items-start gap-2 px-3 py-2.5 rounded-xl bg-bad-soft text-bad-text">
            <AlertTriangle size={14} className="shrink-0 mt-0.5" />
            <p className="text-[12.5px] font-medium leading-snug">
              {belowCostNames.join(', ')} {belowCostNames.length === 1 ? 'is' : 'are'} at or below cost.{' '}
              {isOwner ? 'Owner override, you may still take payment.' : 'Only the owner can sell below cost.'}
            </p>
          </div>
        )}
        {editable && floorWarn && belowCostNames.length === 0 && (
          <div className="flex items-start gap-2 px-3 py-2.5 rounded-xl bg-amber-soft text-amber-text">
            <AlertTriangle size={14} className="shrink-0 mt-0.5" />
            <p className="text-[12.5px] font-medium leading-snug">Some items are below your minimum margin floor.</p>
          </div>
        )}

        {stage === 'payment' ? (
          <p className="text-center text-[12px] text-mute">The bill stays in view. Go back to change it.</p>
        ) : (
          <Button size="lg" disabled={stage !== 'items' || cart.length === 0 || blocked || canPay === false} onClick={onTakePayment}
            aria-keyshortcuts="F10" className="relative w-full justify-between !h-[52px] !rounded-[14px] px-5 !text-[15px]" data-testid="pos-take-payment">
            <span>Take payment</span>
            <span className="inline-flex items-center tabular-nums">{cart.length > 0 ? formatCurrency(shownTotal ?? total) : ''}<Kbd onDark>F10</Kbd></span>
            <LockBadge />
          </Button>
        )}
      </div>
    </aside>
  );
}
