import React, { useCallback, useEffect, useState } from 'react';
import Dialog from '../ui/Dialog';
import { Button } from '../ui/button';
import { Input } from '../ui/input';
import { Seg } from '../documents/DocParts';
import WriteFailure from '../invoices/WriteFailure';
import { cn, generateRef, todayISOInAppTZ } from '../../lib/utils';
import { writeSession } from '../../lib/writeSession';
import { money } from '../../lib/clientView';
import {
  REFUND_METHODS, refundAmountProblem, overLimit, advanceAfter, amountOf, refundFailure,
} from '../../lib/clientRefund';

/**
 * Pay back credit (cash-refund mockup Web 2): amount with a Fill link, Paid
 * with, date, notes. The most is client_refund_limit, read from the server
 * when the dialog opens; the dialog only shows it and checks the typed amount
 * against it ("Only ₹X is held"); refund_client_credit decides.
 *
 * Retry-safe: the refund id is made ONCE when the dialog opens, so a double
 * click, a retry, or a resend after a dropped connection pays once. After a
 * dropped connection the dialog says it may have gone through and offers
 * Check again: if the refund is there, it is done; if not, the same id can be
 * sent again.
 *
 *   readLimit()           -> { limit } | { error }
 *   payBack(form)         -> { success, ... } | { error }   form = { id, amount, method, date, notes }
 *   findRefund(id)        -> Promise<row|null>   (re-read after an unconfirmed save)
 */
export default function PayBackCreditDialog({ open, client, cur = '₹', readLimit, payBack, findRefund, onDone, onClose }) {
  const [id, setId] = useState(null);
  const [limit, setLimit] = useState({ value: null, error: null, loading: false });
  const [amount, setAmount] = useState('');
  const [method, setMethod] = useState('CASH');
  const [date, setDate] = useState(todayISOInAppTZ());
  const [notes, setNotes] = useState('');
  const [busy, setBusy] = useState(false);
  const [failure, setFailure] = useState(null);
  const [session] = useState(() => writeSession(() => generateRef('RFD')));

  const load = useCallback(async () => {
    setLimit({ value: null, error: null, loading: true });
    const res = await readLimit();
    if (res?.error) {
      console.error('[refund] client_refund_limit failed:', res.error);
      setLimit({ value: null, error: String(res.error?.message || res.error), loading: false });
    } else {
      setLimit({ value: res.limit, error: null, loading: false });
    }
  }, [readLimit]);

  useEffect(() => {
    if (!open) return;
    // One id per opened dialog.
    setId(session.open());
    setAmount(''); setMethod('CASH'); setDate(todayISOInAppTZ()); setNotes('');
    setBusy(false); setFailure(null);
    load();
  }, [open]); // eslint-disable-line react-hooks/exhaustive-deps

  if (!open || !client) return null;

  const held = limit.value;
  const problem = held != null ? refundAmountProblem(amount, held, cur, { kind: 'credit' }) : '';
  const over = overLimit(amount, held);
  const sorted = failure ? refundFailure(failure) : null;
  const unconfirmed = sorted?.kind === 'unconfirmed';

  const send = async () => {
    if (session.busy || problem || held == null) return;
    setBusy(true); setFailure(null);
    const out = await session.submit(
      (sid) => payBack({ id: sid, amount: amountOf(amount), method, date, notes: notes.trim() || null }),
      refundFailure);
    setBusy(false);
    if (out.kind !== 'done') {
      if (out.error) { console.error('[refund] pay back failed:', out.error); setFailure(out.error); }
      return;
    }
    const res = out.result || {};
    onDone?.({ id: res.refund_id || out.id, amount: Number(res.amount ?? amountOf(amount)), method: res.method || method, date, notes, client_id: client.id, created_at: new Date().toISOString(), duplicate: !!res.duplicate, credit_left: res.credit_left });
  };

  const reread = async () => {
    const row = await findRefund?.(id);
    if (row) {
      onDone?.({ ...row, duplicate: true });
      return;
    }
    // Not there: nothing was paid. The same id may be sent again.
    setFailure(null);
    load();
  };

  return (
    <Dialog open onClose={busy ? () => {} : onClose} width={500} title="Pay back credit"
      subtitle={held != null
        ? `${client.name} has ${money(held, cur, { paise: 'always' })} with you. Give back some or all of it.`
        : limit.error ? `Could not check how much ${client.name} holds.` : 'Checking how much they hold…'}
      footer={(
        <>
          <Button variant="secondary" onClick={onClose} disabled={busy}>Cancel</Button>
          <Button onClick={send} disabled={busy || unconfirmed || held == null || !!problem}>
            {busy ? 'Paying back' : Number(amountOf(amount)) > 0 ? `Pay back ${money(amountOf(amount), cur)}` : 'Pay back'}
          </Button>
        </>
      )}>
      {limit.error && (
        <p role="alert" className="mb-3 rounded-[10px] bg-bad-soft px-3 py-2 text-[12.5px] text-bad-text">
          {limit.error} <button type="button" onClick={load} className="font-tight font-semibold underline underline-offset-2">Try again</button>
        </p>
      )}
      <div className="grid gap-3">
        <div>
          <div className="mb-[5px] flex items-center justify-between">
            <label htmlFor="payback-amount" className="text-[12px] font-medium text-ink-2">Amount</label>
            {held > 0 && (
              <button type="button" disabled={busy || unconfirmed} onClick={() => setAmount(String(held))}
                className="font-tight text-[12.5px] font-semibold text-amber-text hover:underline underline-offset-4">Fill {money(held, cur)}</button>
            )}
          </div>
          <div className={cn('flex h-[52px] items-center gap-2 rounded-xl px-4 shadow-[inset_0_0_0_1px_var(--color-line)] focus-within:shadow-[inset_0_0_0_2px_var(--color-ink)]', over && '!shadow-[inset_0_0_0_2px_var(--color-bad)]')}>
            <span className="font-tight text-[20px] text-mute">{cur}</span>
            <input id="payback-amount" type="number" step="0.01" min="0" placeholder="0" value={amount} disabled={busy || unconfirmed || held == null}
              aria-invalid={over || undefined} onChange={(e) => setAmount(e.target.value)}
              className="w-full bg-transparent font-tight text-[26px] font-semibold tracking-[-0.02em] tabular-nums outline-none placeholder:text-faint" />
          </div>
          {over && <p role="alert" data-testid="over-limit" className="mt-1.5 text-[12.5px] font-medium text-bad-text">{problem}</p>}
          {sorted?.kind === 'overLimit' && !over && <p role="alert" className="mt-1.5 text-[12.5px] font-medium text-bad-text">{sorted.message}</p>}
        </div>
        <div>
          <span className="mb-[5px] block text-[12px] font-medium text-ink-2">Paid with</span>
          <Seg value={method} onChange={(v) => !busy && !unconfirmed && setMethod(v)} options={REFUND_METHODS} ariaLabel="Paid with" />
        </div>
        <div className="grid grid-cols-2 gap-3">
          <label className="block">
            <span className="mb-[5px] block text-[12px] font-medium text-ink-2">Date</span>
            <Input type="date" value={date} disabled={busy || unconfirmed} onChange={(e) => setDate(e.target.value)} />
          </label>
          <label className="block">
            <span className="mb-[5px] block text-[12px] font-medium text-ink-2">Notes</span>
            <Input value={notes} disabled={busy || unconfirmed} placeholder="Reason or reference" onChange={(e) => setNotes(e.target.value)} />
          </label>
        </div>
      </div>
      {held != null && (
        <div className="mt-3 rounded-xl bg-tile px-3.5 py-2.5 text-[13px] text-ink-2" data-testid="payback-breakdown">
          <div className="flex justify-between py-[3px]"><span>Advance now</span><b className="font-tight font-semibold tabular-nums">{money(held, cur, { paise: 'always' })}</b></div>
          <div className="mt-1 flex justify-between border-t border-[#E9E8E5] pt-[7px]"><span>Advance after this</span><b className="font-tight font-semibold tabular-nums text-ink">{advanceAfter(held, over ? 0 : amount, cur)}</b></div>
        </div>
      )}
      <p className="mt-2.5 text-[12px] text-mute">Shows on their statement and in the cash book.</p>
      {failure && sorted?.kind !== 'overLimit' && (
        <WriteFailure error={failure} noun="refund" className="mt-3" onReread={unconfirmed ? reread : undefined} />
      )}
    </Dialog>
  );
}
