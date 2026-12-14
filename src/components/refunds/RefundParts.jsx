import React, { useEffect } from 'react';
import { createPortal } from 'react-dom';
import { MoreVertical, Printer, Share2, Trash2, X } from 'lucide-react';
import { RowMenu, MenuItem } from '../ui/RowMenu';
import { focusFirst, menuArrowKeys } from '../clients/PaymentRowMenu';
import { formatDate } from '../../lib/utils';
import { whatsappUrl } from '../../lib/clientView';
import { refundTitle, refundSlipText } from '../../lib/clientRefund';

/**
 * The refund row's ⋮ on the statement (cash-refund mockup Web 3): Print
 * slip, Share slip and, for the owner only, Delete refund. No Edit: a refund
 * is never changed. Staff see a quiet line saying who can delete.
 */
export function RefundRowMenu({ refund, cur = '₹', isOwner = false, onPrint, onShare, onDelete }) {
  return (
    <span className="inline-flex" onClick={(e) => e.stopPropagation()}>
      <RowMenu width={250} label={refundTitle(refund, cur)}
        trigger={({ ref, onClick, open }) => (
          <button ref={ref} type="button" aria-label="Refund actions" title="Refund actions" aria-haspopup="menu" aria-expanded={open}
            onClick={(e) => { e.stopPropagation(); onClick(); }}
            className={'m-press -my-1 inline-grid h-7 w-7 place-items-center rounded-xl text-mute hover:bg-well hover:text-ink'
              + (open ? ' bg-well text-ink shadow-[inset_0_0_0_1px_var(--color-line)]' : '')}>
            <MoreVertical size={16} />
          </button>
        )}>
        {(close) => (
          <div ref={focusFirst} onKeyDown={menuArrowKeys}>
            <MenuItem icon={Printer} onClick={() => { close(); onPrint?.(refund); }}>Print slip</MenuItem>
            <MenuItem icon={Share2} onClick={() => { close(); onShare?.(refund); }}>Share slip</MenuItem>
            {isOwner && <MenuItem icon={Trash2} danger onClick={() => { close(); onDelete?.(refund); }}>Delete refund</MenuItem>}
            <p className="px-2.5 pb-1.5 pt-0.5 text-[12px] leading-snug text-body">
              {isOwner
                ? 'A refund cannot be changed. Delete it and enter it again. Owner only.'
                : 'Only the owner can delete a refund. Ask them if this one is wrong.'}
            </p>
          </div>
        )}
      </RowMenu>
    </span>
  );
}

/**
 * Share slip: the slip as text, handed to the device's share sheet, or
 * WhatsApp opened with it filled in. The person presses Send; nothing is
 * ever sent by itself.
 */
export async function shareRefundSlip({ refund, clientName, phone, shopName, cur = '₹' }) {
  const text = refundSlipText({ refund, clientName, shopName, cur, formatDate, returnRef: refund?.return_id ? String(refund.return_id).split('-').pop() : '' });
  if (typeof navigator !== 'undefined' && typeof navigator.share === 'function') {
    try { await navigator.share({ title: 'Refund slip', text }); return 'shared'; } catch (err) {
      if (err?.name === 'AbortError') return 'cancelled';
      console.error('[refund] share sheet failed, opening WhatsApp instead:', err);
    }
  }
  window.open(whatsappUrl(phone || '', text), '_blank', 'noopener');
  return 'whatsapp';
}

/**
 * "Refund paid. ₹1,500 in cash to Lakshmi Bakery." with Print slip
 * (cash-refund mockup Web 3 toast). Dark, bottom right; goes after a while.
 */
export function RefundDoneToast({ toast, onPrint, onClose, ms = 9000 }) {
  useEffect(() => {
    if (!toast) return undefined;
    const t = setTimeout(onClose, ms);
    return () => clearTimeout(t);
  }, [toast, onClose, ms]);
  if (!toast) return null;
  return createPortal(
    <div role="status" data-testid="refund-toast"
      className="fixed bottom-[22px] right-6 z-[220] flex items-center gap-3 rounded-[14px] bg-ink py-3 pl-4 pr-3.5 text-[13.5px] font-medium text-white shadow-[0_16px_30px_-14px_rgba(0,0,0,0.5)]">
      <span><b className="font-semibold">{toast.title}</b> {toast.text}</span>
      {onPrint && (
        <button type="button" onClick={onPrint} className="m-press inline-flex items-center gap-1.5 rounded-pill bg-white/15 px-3 py-1.5 font-tight text-[13px] font-semibold text-white">
          <Printer size={14} /> Print slip
        </button>
      )}
      <button type="button" aria-label="Close" onClick={onClose} className="m-press grid h-6 w-6 place-items-center rounded-full text-white/70 hover:text-white"><X size={14} /></button>
    </div>,
    document.body,
  );
}
