import React from 'react';
import { MoreVertical, Pencil, Trash2, Clock, Loader2, ExternalLink } from 'lucide-react';
import { RowMenu, MenuItem } from '../ui/RowMenu';
import { formatDate, cn } from '../../lib/utils';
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
export const focusFirst = (el) => { if (el) requestAnimationFrame(() => el.querySelector('[role="menuitem"]')?.focus()); };

/** Arrow keys move between a menu's enabled lines. */
export const menuArrowKeys = (e) => {
  if (e.key !== 'ArrowDown' && e.key !== 'ArrowUp') return;
  const items = [...e.currentTarget.querySelectorAll('[role="menuitem"]:not([disabled])')];
  if (!items.length) return;
  const i = items.indexOf(document.activeElement);
  const next = items[(i + (e.key === 'ArrowDown' ? 1 : items.length - 1)) % items.length];
  next?.focus();
  e.preventDefault();
};

/**
 * The menu's lines. The first takes focus when the menu opens and the arrow
 * keys move between them, so the menu works from the keyboard.
 */
/**
 * `hold` (lib/moneyGate): while the balance on screen is a saved copy, both
 * lines stay visible, greyed, with a clock and the reason under them.
 */
export function PaymentMenuItems({ canDelete = true, close, onEdit, onDelete, hold = null }) {
  return (
    <div ref={focusFirst} onKeyDown={menuArrowKeys}>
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

/**
 * The statement's last column stays in view on a narrow window: the cell (and
 * its header) sticks to the right edge of the table's scroll box. It carries
 * the surface colour so rows scrolling under it do not show through; a row's
 * hover/open tint still wins (the row sets it on every td).
 */
export const STICKY_ACTIONS = 'sticky right-0 z-[1] bg-surface';

/**
 * The actions cell of one statement row.
 *   deleting  a delete waiting in this computer's sync queue: "Deleting…" and
 *             no ⋮ (a second delete would only fail at sync). The amounts and
 *             balance on the row stay as they were until the server confirms.
 */
export function PaymentActionsCell({ target, deleting = false, cur, hold, onEdit, onDelete, className, bill = null }) {
  return (
    <td className={cn(className, STICKY_ACTIONS)} data-testid="payment-actions-cell">
      {deleting ? (
        <span role="status" title="Waiting for the next sync. The balance changes once the server confirms."
          className="inline-flex items-center gap-1 whitespace-nowrap font-tight text-[12px] font-semibold text-mute">
          <Loader2 size={12} className="animate-spin" aria-hidden="true" />Deleting…
        </span>
      ) : target ? (
        <PaymentRowMenu target={target} cur={cur} hold={hold} onEdit={onEdit} onDelete={onDelete} />
      ) : bill ? (
        <BillRowMenu {...bill} />
      ) : null}
    </td>
  );
}

/**
 * A bill row's ⋮ on the client statement (Client Account mockup W1, W1b, W2):
 *   a bill     Open bill (Sales) · Edit bill (on Sales) · Delete bill
 *   a GST or Invoices-page invoice
 *              Open invoice · Edit invoice and Delete invoice held, with why
 * A held line stays visible, grey, with a clock; the reason sits under the
 * lines, exactly as the payment menu's saved-copy hold.
 *
 *   target   lib/billDelete billTargetFor(row)
 *   blocks   lib/billDelete billBlocks(sale) -> { edit, del } ('' = allowed)
 */
export function BillRowMenu({ target, blocks, label, onOpen, onEdit, onDelete }) {
  return (
    <span className="inline-flex" onClick={(e) => e.stopPropagation()}>
      <RowMenu width={236} label={label || 'Bill actions'}
        trigger={({ ref, onClick, open }) => (
          <button ref={ref} type="button" aria-label="Bill actions" title="Bill actions" aria-haspopup="menu" aria-expanded={open}
            onClick={(e) => { e.stopPropagation(); onClick(); }}
            className={'m-press -my-1 inline-grid h-7 w-7 place-items-center rounded-xl text-mute hover:bg-well hover:text-ink'
              + (open ? ' bg-well text-ink shadow-[inset_0_0_0_1px_var(--color-line)]' : '')}>
            <MoreVertical size={16} />
          </button>
        )}>
        {(close) => <BillMenuItems target={target} blocks={blocks} close={close} onOpen={onOpen} onEdit={onEdit} onDelete={onDelete} />}
      </RowMenu>
    </span>
  );
}

export function BillMenuItems({ target, blocks = { edit: '', del: '' }, close, onOpen, onEdit, onDelete }) {
  const inv = target.kind === 'invoice';
  const editWhy = inv ? target.reason : blocks.edit;
  const delWhy = inv ? target.reason : blocks.del;
  const reasons = [...new Set([editWhy, delWhy].filter(Boolean))];
  return (
    <div ref={focusFirst} onKeyDown={menuArrowKeys}>
      <MenuItem icon={ExternalLink} hint={inv ? 'Invoices' : 'Sales'} onClick={() => { close(); onOpen?.(target); }}>
        {inv ? 'Open invoice' : 'Open bill'}
      </MenuItem>
      <MenuItem icon={editWhy ? Clock : Pencil} disabled={!!editWhy} title={editWhy || undefined}
        hint={editWhy || inv ? undefined : 'on Sales'} onClick={() => { close(); onEdit?.(target); }}>
        {inv ? 'Edit invoice' : 'Edit bill'}
      </MenuItem>
      <MenuItem icon={delWhy ? Clock : Trash2} danger={!delWhy} disabled={!!delWhy} title={delWhy || undefined}
        onClick={() => { close(); onDelete?.(target); }}>
        {inv ? 'Delete invoice' : 'Delete bill'}
      </MenuItem>
      {reasons.map((r) => (
        <p key={r} className="mt-1 border-t border-sep px-3 pt-2 pb-2.5 text-[12px] leading-snug text-body">{r}</p>
      ))}
    </div>
  );
}
