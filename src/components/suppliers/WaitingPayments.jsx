import React, { useState } from 'react';
import { WarnBox } from './parts';
import { waitingWords } from '../../lib/waitingSupplierPayments';
import { formatCurrency } from '../../lib/utils';

/**
 * The supplier payments of this computer that the lists do not have yet, or that were refused
 * (lib/waitingSupplierPayments): said above the figures they are taken off.
 *
 *   onReadAgain  reads the lists again; a payment with no clear answer is then looked for
 *   onTakeBack   (id) => { ok, why }: for one that the server does not have (lib/takeBackSupplierPayment)
 */
export function WaitingPayments({ waiting = [], suppliers = [], onReadAgain, onTakeBack, className = 'mb-4' }) {
  const [busy, setBusy] = useState(null);
  const [said, setSaid] = useState(null);
  if (!waiting.length && !said) return null;
  const readAgain = waiting.some((w) => ['unsure', 'sent', 'missing'].includes(w.state));
  const nameOf = (w) => (suppliers || []).find((s) => s.id === w.supplierId)?.name || 'a supplier';
  const takeBack = async (w) => {
    const what = `the payment of ${formatCurrency(w.amount)} to ${nameOf(w)}`;
    if (!window.confirm(w.state === 'refused'
      ? `Take ${what} out of the queue? It is then not sent any more, and the amount can be paid again.`
      : `Make ${what} due again? The server is asked for it once more first.`)) return;
    setBusy(w.id);
    setSaid(null);
    const res = await onTakeBack(w.id);
    setBusy(null);
    setSaid(res.ok ? null : `Nothing was changed for ${what}: ${res.why}.`);
  };
  return (
    <WarnBox className={`no-print ${className}`}>
      {waiting.map((w) => (
        <span key={w.id} className="block" data-waiting-payment={w.state}>
          {waitingWords(w, nameOf(w))}
          {onTakeBack && ['refused', 'missing'].includes(w.state) && (
            <>{' '}<button type="button" disabled={busy !== null} className="font-semibold underline" onClick={() => takeBack(w)}>
              {busy === w.id ? 'Asking the server…' : w.state === 'refused' ? 'Take it out of the queue' : 'Make it due again'}
            </button></>
          )}
        </span>
      ))}
      {said && <span className="block font-semibold" role="alert">{said}</span>}
      {readAgain && <button type="button" className="font-semibold underline" onClick={() => onReadAgain?.()}>Read again</button>}
    </WarnBox>
  );
}
