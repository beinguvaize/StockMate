import React from 'react';
import { MoreVertical, Pencil, Trash2, Clock } from 'lucide-react';
import { RowMenu, MenuItem } from '../ui/RowMenu';
import { formatDate } from '../../lib/utils';
import { money } from '../../lib/clientView';

/**
 * A payment row's ⋮ menu on the client ledger (approved mockup clients-19):
 * Edit payment, Delete payment. The shared RowMenu does the closing (outside
 * click, Escape, scroll). Clicks are stopped here so the ⋮ and the menu,
 * which React bubbles through its portal, never expand or collapse the row.
 */
export default function PaymentRowMenu({ target, cur = '₹', canDelete = true, onEdit, onDelete, hold = null }) {
  return (
    <span className="inline-flex" onClick={(e) => e.stopPropagation()}>
      <RowMenu width={200} label={`Payment of ${money(target.amount, cur)} on ${formatDate(target.date)}`}
        trigger={({ ref, onClick, open }) => (
          <button ref={ref} type="button" aria-label="Payment actions" title="Payment actions" aria-haspopup="menu" aria-expanded={open}
            onClick={(e) => { e.stopPropagation(); onClick(); }}
            className={'m-press -my-1 inline-grid h-7 w-7 place-items-center rounded-xl text-mute hover:bg-well hover:text-ink'
              + (open ? ' bg-well text-ink shadow-[inset_0_0_0_1px_var(--color-line)]' : '')}>
            <MoreVertical size={16} />
          </button>
        )}>
        {(close) => <PaymentMenuItems canDelete={canDelete} close={close} hold={hold} onEdit={() => onEdit?.(target)} onDelete={() => onDelete?.(target)} />}
      </RowMenu>
    </span>
  );
}

// A stable ref callback, so a re-render does not pull focus back to the first line.
const focusFirst = (el) => { if (el) requestAnimationFrame(() => el.querySelector('[role="menuitem"]')?.focus()); };

/**
 * The menu's lines. The first takes focus when the menu opens and the arrow
 * keys move between them, so the menu works from the keyboard.
 */
/**
 * `hold` (lib/moneyGate): while the balance on screen is a saved copy, both
 * lines stay visible, greyed, with a clock and the reason under them.
 */
export function PaymentMenuItems({ canDelete = true, close, onEdit, onDelete, hold = null }) {
  const onKeyDown = (e) => {
    if (e.key !== 'ArrowDown' && e.key !== 'ArrowUp') return;
    const items = [...e.currentTarget.querySelectorAll('[role="menuitem"]:not([disabled])')];
    const i = items.indexOf(document.activeElement);
    const next = items[(i + (e.key === 'ArrowDown' ? 1 : items.length - 1)) % items.length];
    next?.focus();
    e.preventDefault();
  };
  return (
    <div ref={focusFirst} onKeyDown={onKeyDown}>
      {hold?.held ? (<>
        <MenuItem icon={Clock} disabled title={hold.reason}>Edit payment</MenuItem>
        {canDelete && <MenuItem icon={Clock} disabled title={hold.reason}>Delete payment</MenuItem>}
        <p className="mt-1 border-t border-sep px-3 pt-2 pb-2.5 text-[12px] leading-snug text-body">{hold.reason}</p>
      </>) : (<>
        <MenuItem icon={Pencil} onClick={() => { close(); onEdit(); }}>Edit payment</MenuItem>
        {canDelete && <MenuItem icon={Trash2} danger onClick={() => { close(); onDelete(); }}>Delete payment</MenuItem>}
      </>)}
    </div>
  );
}
