import React, { useEffect, useRef, useState } from 'react';
import { Trash2 } from 'lucide-react';
import Dialog from '../ui/Dialog';
import { Button } from '../ui/button';
import { Input } from '../ui/input';
import { Seg } from '../documents/DocParts';
import WriteFailure from '../invoices/WriteFailure';
import { cn, formatDate } from '../../lib/utils';
import { dateBounds, dateProblem } from '../../lib/billDate';
import { money } from '../../lib/clientView';
import { EDIT_METHODS, editPatch, editProblem, mayHaveSaved, owesAfter, runPaymentWrite } from './paymentActions';

/**
 * Edit payment (approved mockup clients-20), from a payment row's ⋮ menu on
 * the account page. Saving is today's edit_client_payment (the payment is
 * edited in place and the client's allocations replayed by the server),
 * through usePeople, unchanged. "Delete payment" does not delete here: it
 * hands the payment to the page, which opens the one Delete this payment?
 * dialog the row menu also opens.
 */
export default function EditPaymentDialog({ target, clientName, cur = '₹', balance = null, canDelete = true, editClientPayment, onAskDelete, onDone, onClose, onReread }) {
  const open = !!target;
  const [form, setForm] = useState({ amount: '', date: '', method: 'CASH', notes: '' });
  const [problem, setProblem] = useState('');
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState(null);
  const inFlight = useRef(false);
  useEffect(() => {
    if (!open) return;
    setForm({ amount: String(Number(target.amount) || 0), date: target.date || '', method: target.method || 'CASH', notes: target.notes || '' });
    setProblem(''); setBusy(false); setFailure(null); inFlight.current = false;
  }, [open, target?.id]); // eslint-disable-line react-hooks/exhaustive-deps
  if (!open) return null;

  const save = () => {
    const p = editProblem(form) || (form.date ? dateProblem(form.date, { what: 'payment' }) : '');
    setProblem(p);
    if (p) return;
    runPaymentWrite(() => editClientPayment(target.id, editPatch(target, form)), {
      guard: inFlight, noun: 'change',
      onStart: () => { setBusy(true); setFailure(null); },
      onFail: setFailure,
      onDone: (res) => onDone?.('change', res),
      onSettle: () => setBusy(false),
    });
  };

  return (
    <EditPaymentView target={target} clientName={clientName} cur={cur} balance={balance} canDelete={canDelete}
      form={form} setField={(k, v) => { setProblem(''); setForm(f => ({ ...f, [k]: v })); }}
      problem={problem} busy={busy} failure={failure}
      onSave={save} onAskDelete={() => onAskDelete?.(target)} onClose={onClose}
      onReread={onReread ? async () => { await onReread(); onClose(); } : undefined} />
  );
}

/** The dialog itself, all state passed in (so its wiring can be tested without a browser). */
export function EditPaymentView({ target, clientName, cur, balance, canDelete, form, setField, problem, busy, failure, onSave, onAskDelete, onClose, onReread }) {
  const unconfirmed = mayHaveSaved(failure);
  const amt = Number(form.amount);
  const after = amt > 0 ? owesAfter(balance, target.amount, amt) : null;
  // A name with more than 20 characters in a row breaks, so the amount stays in the card.
  const longWord = /\S{21}/.test(clientName || '');
  const lbl = 'mb-[5px] block text-[12px] font-medium text-ink-2';
  return (
    <Dialog open onClose={busy ? () => {} : onClose} width={460} label="Edit payment"
      title="Edit payment"
      subtitle={`Received ${formatDate(target.date)}${target.methodLabel ? ` by ${target.methodLabel}` : ''} · now ${money(target.amount, cur)}`}>
      <div className="grid gap-3.5">
        <div>
          <label htmlFor="edit-pay-amount" className={lbl}>Amount</label>
          <div className="flex h-[52px] items-center gap-2 rounded-xl px-4 shadow-[inset_0_0_0_1px_var(--color-line)] focus-within:shadow-[inset_0_0_0_2px_var(--color-ink)]">
            <span className="font-tight text-[20px] text-mute">{cur}</span>
            <input id="edit-pay-amount" type="number" inputMode="decimal" step="0.01" autoFocus value={form.amount} disabled={busy}
              onChange={(e) => setField('amount', e.target.value)}
              className="w-full bg-transparent font-tight text-[26px] font-semibold tracking-[-0.02em] tabular-nums outline-none" />
          </div>
        </div>
        <label className="block">
          <span className={lbl}>Date</span>
          <Input id="edit-pay-date" type="date" value={form.date} {...dateBounds()} disabled={busy} onChange={(e) => setField('date', e.target.value)} />
        </label>
        <div>
          <span className={lbl}>Method</span>
          <Seg value={form.method} onChange={(v) => !busy && setField('method', v)} options={EDIT_METHODS} ariaLabel="Method"
            className="flex w-full [&>button]:flex-1" />
        </div>
        <label className="block">
          <span className={lbl}>Note</span>
          <Input id="edit-pay-note" value={form.notes} disabled={busy} placeholder="Cheque number or reference" onChange={(e) => setField('notes', e.target.value)} />
        </label>
      </div>
      {after !== null && (
        <div className="mt-3.5 flex items-center justify-between rounded-[10px] bg-tile px-3 py-2.5 text-[13px] text-body">
          <span className={longWord ? 'min-w-0 pr-3' : undefined}>{clientName} owes after</span>
          <b className={cn('font-tight text-[13.5px] font-semibold text-ink tabular-nums', longWord && 'text-right')}>
            {money(after, cur)}<small className="ml-1.5 font-sans text-[12px] font-medium text-mute">now {money(balance, cur)}</small>
          </b>
        </div>
      )}
      <span className="mt-2 block text-[12px] text-mute">
        The payment stays on the statement. {clientName ? `${clientName}’s` : 'The'} balance is worked out again from all payments.
      </span>
      {problem && <p role="alert" className="mt-3 rounded-[10px] bg-bad-soft px-3 py-2 text-[12.5px] text-bad-text">{problem}</p>}
      <WriteFailure error={failure} noun="change" className="mt-3" onReread={onReread} />
      <div className="mt-5 flex items-center gap-2">
        {canDelete && (
          <button type="button" onClick={onAskDelete} disabled={busy || unconfirmed}
            className="m-press mr-auto inline-flex items-center gap-1.5 rounded-pill px-2.5 py-2 font-tight text-[13px] font-semibold text-bad-text hover:bg-bad-soft disabled:pointer-events-none disabled:opacity-50">
            <Trash2 size={15} /> Delete payment
          </button>
        )}
        <Button variant="secondary" onClick={onClose} disabled={busy} className={canDelete ? '' : 'ml-auto'}>Cancel</Button>
        <Button onClick={onSave} disabled={busy || unconfirmed}>{busy ? 'Saving' : 'Save changes'}</Button>
      </div>
    </Dialog>
  );
}
