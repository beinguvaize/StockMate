import React from 'react';
import { WarnBox } from './parts';
import { waitingWords } from '../../lib/waitingSupplierPayments';

/**
 * The supplier payments that wait in this computer's queue, or were refused (lib/waitingSupplierPayments): said above
 * the figures they are taken off. An answer that is not clear can be looked for: `onReadAgain` reads the list again.
 */
export function WaitingPayments({ waiting = [], suppliers = [], onReadAgain, className = 'mb-4' }) {
  if (!waiting.length) return null;
  const readAgain = waiting.some((w) => w.state === 'unsure' || w.state === 'sent');
  return (
    <WarnBox className={`no-print ${className}`}>
      {waiting.map((w) => (
        <span key={w.id} className="block" data-waiting-payment={w.state}>
          {waitingWords(w, (suppliers || []).find((s) => s.id === w.supplierId)?.name || 'a supplier')}
        </span>
      ))}
      {readAgain && <button type="button" className="font-semibold underline" onClick={() => onReadAgain?.()}>Read again</button>}
    </WarnBox>
  );
}
