import React from 'react';
import {
  Store, Truck, UtensilsCrossed, CalendarDays,
  ShoppingBasket, Hammer, PencilLine, Croissant, Fish, Smartphone, Cog, Shapes,
} from 'lucide-react';
import OptionCard from '../ui/OptionCard';
import { SELLS_LABELS } from '../../lib/verticals';

/** Pieces the sign-up question and Settings share (approved industry pictures, stage 1). */

export const TYPE_ICONS = { RETAIL: <Store />, WHOLESALE: <Truck />, RESTAURANT: <UtensilsCrossed />, SERVICES: <CalendarDays /> };

const SELLS_ICONS = {
  grocery: <ShoppingBasket />, hardware: <Hammer />, stationery: <PencilLine />, bakery: <Croissant />,
  vegetables_fish: <Fish />, mobile: <Smartphone />, parts: <Cog />, other: <Shapes />,
};

export const SoonPill = () => (
  <span className="shrink-0 whitespace-nowrap rounded-pill bg-well px-2.5 py-1 font-tight text-[12px] font-semibold text-body">Coming soon</span>
);

/** What a Shop sells: eight cards, two across. */
export const SellsGrid = ({ value, onPick, disabled }) => (
  <div role="radiogroup" aria-label="What you sell" className="grid grid-cols-2 gap-2.5">
    {Object.entries(SELLS_LABELS).map(([id, label]) => (
      <OptionCard key={id} title={label} icon={SELLS_ICONS[id]} selected={value === id} disabled={disabled}
        onClick={() => onPick(id)} className="!py-4" />
    ))}
  </div>
);
