import { useState } from 'react';
import WriteFailure from '../invoices/WriteFailure';
import { classifyWrite, messageOf } from '../../lib/serverReach';

/**
 * A client payment that failed, on every screen that records one. When it may
 * have saved, "Check again" asks the server for that payment and waits
 * (lib/clientPaymentCheck). `onChecked` gets the answer only when there is
 * one; a check that failed says so here and the screen stays as it was, with a way
 * to go on after a question (result.goOn): a counter never waits for a server.
 */
export default function PaymentFailure({ error, onCheck, onChecked, className }) {
  const [checking, setChecking] = useState(false);
  const [problem, setProblem] = useState('');
  const [goOn, setGoOn] = useState(null);
  if (!error) return null;

  const check = async () => {
    setChecking(true);
    setProblem('');
    setGoOn(null);
    const result = await onCheck();
    setChecking(false);
    if (!result || result.state === 'failed') {
      setProblem(messageOf(result?.error) || 'The server did not answer.');
      setGoOn(() => result?.goOn || null);
    }
    else onChecked(result);
  };

  return (
    <div className={className}>
      <WriteFailure error={error} noun="payment" onReread={onCheck && !checking ? check : undefined} />
      {classifyWrite(error).maySaved && (checking || problem) && (
        <p role="status" className="mt-1.5 text-[12.5px] text-body">
          {checking ? 'Checking with the server…' : `The check failed, so it is still not known whether this payment saved. ${problem}`}
          {!checking && goOn && (
            <button type="button" onClick={() => { const result = goOn((words) => window.confirm(words)); if (result) { setProblem(''); setGoOn(null); onChecked(result); } }}
              className="ml-1.5 font-tight font-semibold underline underline-offset-2">Go on without the check</button>
          )}
        </p>
      )}
    </div>
  );
}
