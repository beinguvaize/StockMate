import React from 'react';
import { Check, CloudOff, Copy, Loader2, SearchX, Undo2, WifiOff } from 'lucide-react';
import { LOOKUP_WORDS } from '../../../lib/catalogLookup';
import { cn } from '../../../lib/utils';
import { ProductAvatar } from './parts';

/** The pieces of barcode fill on Add Product (approved barcode-fill board). */

const ICONS = { looking: Loader2, found: Check, part: Check, none: SearchX, fail: CloudOff, dup: Copy, offline: WifiOff };

/** The line beside the barcode box. Always there, so a screen reader hears it change. */
export function LookStatus({ kind, onSee }) {
  const Icon = ICONS[kind];
  return (
    <div role="status" className={cn('flex items-center gap-2 text-[13.5px] font-medium md:h-[63px] md:pt-[21px]',
      !kind && 'max-md:hidden', kind === 'dup' ? 'text-amber-text' : kind === 'found' || kind === 'part' ? 'text-good-text' : 'text-body')}>
      {kind && <Icon size={16} aria-hidden="true" className={cn('shrink-0', kind === 'looking' && 'animate-spin')} />}
      {kind && (
        <span>
          {LOOKUP_WORDS[kind]}
          {kind === 'dup' && onSee && <> <button type="button" onClick={onSee} className="font-tight font-semibold underline underline-offset-2">See it</button></>}
        </span>
      )}
    </div>
  );
}

/** What was found, where it came from, and the way back. */
export function LookCard({ look, onUndo }) {
  if (look.kind !== 'found') return null;
  const { name, category, item } = look.answer;
  const parts = [item.brand && `Brand: ${item.brand}`, item.pack_size && `Size: ${item.pack_size}`, category && `Category: ${category}`];
  return (
    <div className="flex items-center gap-3.5 rounded-xl bg-tile px-3.5 py-3 md:col-span-2" data-testid="barcode-card">
      {/* `pictures`: the category drawing, once the POS pictures are in. Letters until then. */}
      <ProductAvatar product={{ name, category: item.category_label }} size="md" pictures />
      <div className="min-w-0 flex-1">
        <b className="block font-tight text-[14.5px] font-semibold text-ink">{name}</b>
        <span className="block text-[13px] text-ink-2">{parts.filter(Boolean).join(' · ')}</span>
        <span className="mt-0.5 block text-[12.5px] text-body">From {item.source_label || 'Open Food Facts'}. Check before you save.</span>
      </div>
      <button type="button" onClick={onUndo}
        className="m-press inline-flex h-9 shrink-0 items-center gap-1.5 rounded-pill bg-surface px-3.5 font-tight text-[13px] font-semibold text-ink-2 shadow-[inset_0_0_0_1px_var(--color-line)] hover:bg-tile">
        <Undo2 size={14} aria-hidden="true" />Undo
      </button>
    </div>
  );
}

export const FilledTag = () => (
  <span className="mb-1.5 rounded-pill bg-good-soft px-2 py-px font-tight text-[11.5px] font-semibold text-good-text">Filled for you</span>
);

/** Ours, waiting below his. */
export const Suggestion = ({ lead, value, onUse }) => (
  <div className="mt-2 flex items-center gap-2.5 text-[13px] text-body">
    <span>{lead} <b className="font-semibold text-ink">{value}</b></span>
    <button type="button" onClick={onUse} aria-label={`Use ${value}`}
      className="m-press h-7 shrink-0 rounded-pill bg-amber-soft px-3 font-tight text-[12.5px] font-semibold text-amber-text">Use</button>
  </div>
);
