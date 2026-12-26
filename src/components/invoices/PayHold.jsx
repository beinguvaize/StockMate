import React from 'react';
import WriteFailure from './WriteFailure';

/** What hooks/useInvoicePay says about the last payment, above the Record button. */
export default function PayHold({ hold, onCheck, className }) {
  if (!hold) return null;
  return (
    <div className={className}>
      {hold.error && <WriteFailure error={hold.error} noun="payment" />}
      {hold.state === 'failed' ? (
        <p role="alert" className="mt-1.5 rounded-[10px] bg-amber-soft px-3 py-2.5 text-[12.5px] text-amber-text">
          This invoice could not be read again after its last payment, so what is due here may be old.{' '}
          <button type="button" onClick={onCheck} className="font-tight font-semibold underline underline-offset-2">Try again</button>
        </p>
      ) : (
        <p role="status" className="mt-1.5 text-[12.5px] text-body">
          {hold.state === 'reading' ? 'Reading this invoice again from the server…' : hold.words}
        </p>
      )}
    </div>
  );
}
