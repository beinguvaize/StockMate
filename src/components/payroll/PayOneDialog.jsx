import React, { useEffect, useRef, useState } from 'react';
import { Banknote, Smartphone, Landmark } from 'lucide-react';
import Dialog from '../ui/Dialog';
import { Button } from '../ui/button';
import OptionCard, { OptionGroup } from '../ui/OptionCard';
import { fetchPayRun } from '../../lib/payRunClient';
import { payOne, payFailureText, costFailureText } from '../../lib/payrollCommit';
import { monthBounds, monthWords } from '../../lib/payrollView';
import { shadowPayRun } from '../../lib/rustcore/payrollShadow';
import { inr } from './parts';

/**
 * Pay one person what they are still owed for a month: the employee panel's
 * "Pay ₹7,000" (mockup 03) and the profile's "Pay now" (21).
 *
 * The amount is the server's, worked out again at the moment of paying, and
 * only this person's line is saved -- what the phone's employee sheet does.
 */
const ICON = { CASH: <Banknote />, UPI: <Smartphone />, BANK: <Landmark /> };

export default function PayOneDialog({ open, onClose, tenantId, employee, month, amount, accountFor, processPayroll, onPaid, employees = [], records = null }) {
  const [method, setMethod] = useState('CASH');
  const [shown, setShown] = useState(amount);
  const [busy, setBusy] = useState(false);
  const [msg, setMsg] = useState(null);       // { tone, text }
  const runId = useRef(null);
  // The last press of THIS run id may have saved (its reply was lost).
  const maySavedBefore = useRef(false);

  useEffect(() => {
    if (!open) return;
    setShown(amount);
    setMsg(null);
    setBusy(false);
    runId.current = crypto.randomUUID();
    maySavedBefore.current = false;
  }, [open, amount, employee?.id, month]);

  const win = monthBounds(month);
  const go = async () => {
    if (busy || !win || !employee) return;
    setBusy(true);
    setMsg(null);
    const out = await payOne({
      cost: async (ids) => {
        const data = await fetchPayRun({ tenantId, from: win.from, to: win.to, includeOnLeave: ids });
        // The Rust core's second opinion (hooks/usePayRunCheck says when): not waited for, changes nothing.
        shadowPayRun(tenantId, data?.run, { employees, records });
        return data;
      },
      save: processPayroll,
      runId: runId.current,
      method,
      employeeId: employee.id,
      shownAmount: shown,
    });
    setBusy(false);
    if (out.status === 'saved') { onPaid?.(out.line, method, out.result); onClose(); return; }
    if (out.status === 'nothing') { setMsg({ tone: 'info', text: `Nothing is left to pay ${employee.name} for ${monthWords(month)}.` }); return; }
    if (out.status === 'changed') {
      setShown(out.line.netPay);
      setMsg({ tone: 'warn', text: `The amount is now ${inr(out.line.netPay)}: attendance or a payment changed since this opened. Check it and press Pay again.` });
      return;
    }
    if (out.status === 'cost-failed') {
      // Keep "may already be saved" from the press before: this one sent nothing.
      const before = maySavedBefore.current;
      setMsg({ tone: before ? 'warn' : 'bad', text: costFailureText(out.error, { maySavedBefore: before, again: 'Press Pay again' }) });
      return;
    }
    if (out.failure.maySaved) maySavedBefore.current = true;
    // Refused as a repeat: the amount was worked out again with that run counted.
    if (out.recosted) {
      if (!out.line || Number(out.line.netPay) <= 0) {
        setMsg({ tone: 'info', text: `${out.failure.detail} Nothing is left to pay ${employee.name} for ${monthWords(month)}.` });
        return;
      }
      setShown(out.line.netPay);
    }
    setMsg({ tone: out.failure.alreadySaved ? 'info' : (out.failure.maySaved || out.failure.repeat) ? 'warn' : 'bad', text: payFailureText(out.failure, { again: 'Press Pay again' }) });
  };

  const acc = (m) => accountFor?.(m);
  return (
    <Dialog open={open} onClose={busy ? () => {} : onClose} width={460} title={`Pay ${employee?.name || ''}`}
      subtitle={`${inr(shown)} still to pay for ${monthWords(month)}`}>
      <span className="mb-2 block font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">Paid by</span>
      <OptionGroup cols={3} aria-label="Paid by">
        {['CASH', 'UPI', 'BANK'].map((m) => (
          <OptionCard key={m} selected={method === m} onClick={() => setMethod(m)} icon={ICON[m]}
            title={{ CASH: 'Cash', UPI: 'UPI', BANK: 'Bank' }[m]} hint={acc(m) || undefined} />
        ))}
      </OptionGroup>
      <p className="mt-3 text-[12.5px] text-body">One salary expense of {inr(shown)} goes to DayBook, the P&amp;L and {acc(method) || 'the matching account'}.</p>
      {msg && (
        <p role="alert" className={`mt-3 rounded-[10px] px-3 py-2 text-[12.5px] break-words ${msg.tone === 'bad' ? 'bg-bad-soft text-bad-text' : msg.tone === 'warn' ? 'bg-amber-soft text-amber-text' : 'bg-tile text-ink-2'}`}>{msg.text}</p>
      )}
      <div className="mt-5 flex gap-2 [&>*]:flex-1">
        <Button variant="secondary" onClick={onClose} disabled={busy}>Cancel</Button>
        <Button onClick={go} disabled={busy || !(Number(shown) > 0)}>{busy ? 'Paying…' : `Pay ${inr(shown)}`}</Button>
      </div>
    </Dialog>
  );
}
