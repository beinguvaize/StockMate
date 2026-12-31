import React from 'react';
import { ArrowUpRight } from 'lucide-react';
import Dialog from '../ui/Dialog';
import { Button } from '../ui/button';
import { formatDate } from '../../lib/utils';
import { refusalWords } from '../../lib/clientRefund';

/**
 * Void bill / Undo return refused while a refund stands (cash-refund mockup
 * Web 5; server HINT RETURN_HAS_REFUND). Refused, not hidden: one action for
 * the owner, "Delete the refund first"; a staff login sees Close and
 * "Ask the owner to delete the refund".
 *
 *   info  { what: 'undo'|'void', refund (row or null), saleRef, clientName, message }
 *         `message` is the server's own words, shown when the refund itself
 *         could not be read back.
 */
export default function RefundRefusalDialog({ info, isOwner = false, cur = '₹', onDeleteFirst, onClose }) {
  if (!info) return null;
  const w = refusalWords({ ...info, isOwner, cur, formatDate });
  const body = info.refund ? w.body : (info.message || w.body);
  return (
    <Dialog open onClose={onClose} width={480} label={w.title}
      header={(
        <div className="flex items-start gap-3">
          <span className="grid h-10 w-10 flex-none place-items-center rounded-full bg-out-soft text-out"><ArrowUpRight size={19} /></span>
          <div className="min-w-0">
            <h3 className="font-tight text-[18px] font-semibold tracking-[-0.01em]">{w.title}</h3>
            <p className="mt-0.5 text-[13px] leading-snug text-body" data-testid="refusal-body">{body}</p>
          </div>
        </div>
      )}
      footer={isOwner && info.refund ? (
        <>
          <Button variant="secondary" onClick={onClose}>Close</Button>
          <Button onClick={() => onDeleteFirst?.(info)}>Delete the refund first</Button>
        </>
      ) : (
        <Button variant="secondary" onClick={onClose}>Close</Button>
      )}>
      <p className="text-[12px] text-mute">{w.fine}</p>
    </Dialog>
  );
}
