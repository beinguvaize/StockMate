import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { ArrowDown, AlertTriangle, Circle, CircleDot } from 'lucide-react';
import Dialog from '../ui/Dialog';
import { Button } from '../ui/button';
import { cn } from '../../lib/utils';
import { supabase } from '../../lib/supabase';
import { dayMonth } from '../../lib/clientView';
import { useAccounts } from '../../hooks/useAccounts';
import { mergedBalance } from '../../lib/accountsView';
import { billMoney, afterReversal, rupees, methodWords, collectionWhen, canSendAgain } from '../../lib/reverseCollection';
import { newReverseSession, amountProblem, canReview, sendReversal, defaultReverseAmount, confirmWords } from '../../lib/reverseFlow';

/**
 * Reverse a later collection (mockup reverse-collection, s2 + s5).
 * Pick one (if several) -> amount + reason -> Review -> a red confirm.
 * ReverseCollectionView draws; ReverseCollectionDialog holds the state.
 */
const stamp = (row) => dayMonth(String(row.date || '').slice(0, 10)) || '';

const Eyebrow = ({ children }) => <span className="font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">{children}</span>;

function CollectionCard({ c, cur, className }) {
  return (
    <div className={cn('flex items-center gap-2.5 rounded-xl bg-tile px-3 py-2.5', className)}>
      <span className="grid h-7 w-7 shrink-0 place-items-center rounded-full bg-good-soft text-good-text"><ArrowDown size={14} /></span>
      <span className="min-w-0 flex-1">
        <b className="block font-tight text-[13.5px] font-semibold">Collected {collectionWhen(c.row)}</b>
        <small className="block text-[12px] text-mute">{stamp(c.row)}</small>
      </span>
      <b className="font-tight text-[13.5px] font-semibold tabular-nums">{rupees(c.amount, cur)}</b>
    </div>
  );
}

/** The cash or bank account would go below zero: a warning, never a block. Reads the accounts' own balances. */
export function LowBalanceWarning({ tenantId, row, amount, cur = '₹' }) {
  const { accounts, balances, ledgerError, ledgerLoading } = useAccounts(tenantId);
  if (ledgerLoading || ledgerError || !row?.account_id) return null;
  const known = (accounts || []).some((a) => a.id === row.account_id);
  if (!known) return null;
  const after = mergedBalance(row.account_id, accounts, balances) - Number(amount || 0);
  if (after >= 0) return null;
  const name = methodWords(row.mode);
  return (
    <p role="alert" data-testid="reverse-low-balance" className="mt-3 flex gap-2 rounded-xl bg-amber-soft px-3 py-2.5 text-[12.5px] text-amber-text">
      <AlertTriangle size={15} className="mt-px shrink-0" />
      <span>{name} will go below zero (−{rupees(-after, cur)}) after this. You can still reverse it.</span>
    </p>
  );
}

export function ReverseCollectionView({
  sale, cur = '₹', why = null,
  step, choices = [], chosenId, onChoose, onContinue,
  collection, amountText, onAmount, reason, onReason,
  after, confirmSentence, clientLine, warning = null,
  failure = null, rereadNote = '', sending = false,
  onReview, onBack, onCancel, onConfirm, onReread,
  till = null, confirmHidden = false, backDisabled = false, resend = false,
}) {
  const left = collection?.left ?? 0;
  const problem = collection && amountText !== '' ? amountProblem(amountText, left, cur) : '';
  const ok = collection && canReview(amountText, left, reason);
  const amt = Number(amountText) || 0;
  const subtitle = `${sale.ref} · ${sale.clientName}${why ? ` · ${why}` : ''}`;

  const body = (() => {
    if (step === 'loading') return <p className="py-6 text-center text-[13px] text-body">Reading this bill's cash rows…</p>;
    if (step === 'empty') return <p className="py-6 text-center text-[13px] text-body" data-testid="reverse-empty">This bill has no collection left to reverse.</p>;
    if (step === 'error') return <p role="alert" className="rounded-xl bg-bad-soft px-3 py-2.5 text-[13px] text-bad-text">{failure?.text}</p>;
    if (step === 'pick') {
      return (
        <div>
          <p className="mb-2.5 text-[13px] text-ink-2">This bill has more than one collection. Choose which one to reverse.</p>
          {till && (
            <div className="mb-1.5 flex items-center gap-2.5 rounded-xl bg-tile px-3 py-2.5">
              <span className="grid h-7 w-7 shrink-0 place-items-center rounded-full bg-well text-body text-[12px]">{cur}</span>
              <span className="min-w-0 flex-1"><b className="block font-tight text-[13.5px] font-semibold">At the till</b><small className="block text-[12px] text-mute">{till.when} · not reversible here</small></span>
              <b className="font-tight text-[13.5px] font-semibold tabular-nums">{rupees(till.amount, cur)}</b>
            </div>
          )}
          <div role="radiogroup" aria-label="Collection to reverse" className="grid gap-1.5">
            {choices.map((c) => {
              const on = c.row.id === chosenId;
              const Icon = on ? CircleDot : Circle;
              return (
                <div key={c.row.id} role="radio" aria-checked={on} tabIndex={0} onClick={() => onChoose(c.row.id)}
                  onKeyDown={(e) => { if (e.key === ' ' || e.key === 'Enter') { e.preventDefault(); onChoose(c.row.id); } }}
                  className={cn('flex cursor-pointer items-center gap-2.5 rounded-xl px-3 py-2.5 text-left', on ? 'shadow-[inset_0_0_0_2px_var(--color-ink)]' : 'shadow-[inset_0_0_0_1px_var(--color-line)] hover:bg-tile')}>
                  <Icon size={18} className={on ? 'text-ink' : 'text-good-text'} />
                  <span className="min-w-0 flex-1">
                    <b className="block font-tight text-[13.5px] font-semibold">Collected {collectionWhen(c.row)}</b>
                    <small className="block text-[12px] text-mute">{c.reversed > 0 ? `${rupees(c.reversed, cur)} already reversed` : stamp(c.row)}</small>
                  </span>
                  <span className="text-right"><b className="block font-tight text-[13.5px] font-semibold tabular-nums">{rupees(c.amount, cur)}</b><small className="block text-[11.5px] text-mute">{rupees(c.left, cur)} left</small></span>
                </div>
              );
            })}
          </div>
          <p className="mt-2.5 text-[12px] text-mute">Client receipts are changed on the receipt, not here.</p>
        </div>
      );
    }
    if (step === 'confirm') {
      return (
        <div>
          <div className="rounded-xl bg-bad-soft px-3.5 py-3 text-[13px] text-ink">
            <b className="block font-tight text-[13px] font-semibold">What will happen</b>
            <p className="mt-1 text-[14px] leading-snug" data-testid="reverse-sentence">{confirmSentence}</p>
            <ul className="mt-2 list-disc space-y-1 pl-4 text-[12.5px] text-ink-2">
              <li>A "Collection reversed" row is added to the cash book, dated today. Nothing is deleted.</li>
              {clientLine && <li>{clientLine}</li>}
              <li>Reason: "{String(reason).trim()}"</li>
            </ul>
          </div>
          {warning}
          {failure && <Failure failure={failure} onReread={onReread} />}
          {rereadNote && <p className="mt-2 text-[12.5px] text-body" role="status">{rereadNote}</p>}
        </div>
      );
    }
    // form
    return (
      <div>
        <CollectionCard c={collection} cur={cur} />
        <label htmlFor="reverse-amount" className="mt-3.5 mb-1.5 block text-[12px] font-medium text-ink-2">Amount to reverse</label>
        <div className={cn('flex h-10 items-center gap-1.5 rounded-[10px] px-3', problem ? 'shadow-[inset_0_0_0_2px_var(--color-bad)]' : 'shadow-[inset_0_0_0_1px_var(--color-line)] focus-within:shadow-[inset_0_0_0_2px_var(--color-ink)]')}>
          <span className="font-tight text-[15px] text-mute">{cur}</span>
          <input id="reverse-amount" type="number" inputMode="decimal" min="0" step="0.01" autoFocus value={amountText}
            onChange={(e) => onAmount(e.target.value)}
            onKeyDown={(e) => { if (e.key === 'Enter') { e.preventDefault(); if (ok) onReview(); } }}
            aria-invalid={!!problem} aria-describedby="reverse-amount-help"
            className="w-full bg-transparent font-tight text-[17px] font-semibold tabular-nums outline-none" />
        </div>
        <p id="reverse-amount-help" className={cn('mt-1 flex items-center gap-1 text-[12px]', problem ? 'text-bad-text' : 'text-mute')}>
          {problem
            ? <><AlertTriangle size={13} /> {problem}</>
            : `${rupees(left, cur)} left to reverse on this collection.${collection.left < collection.amount || amt < left ? ' Lower it for a part reversal.' : ''}`}
        </p>
        <div className="mt-3 flex items-baseline justify-between">
          <label htmlFor="reverse-reason" className="text-[12px] font-medium text-ink-2">Reason</label>
          <span className="text-[12px] text-bad-text">Required</span>
        </div>
        <textarea id="reverse-reason" rows={2} value={reason} onChange={(e) => onReason(e.target.value)}
          onKeyDown={(e) => { if (e.key === 'Enter' && !e.shiftKey) { e.preventDefault(); if (ok) onReview(); } }}
          placeholder="e.g. Typed 600, customer paid 60"
          className="mt-1.5 w-full resize-none rounded-[10px] bg-surface px-3 py-2.5 text-[14px] text-ink shadow-[inset_0_0_0_1px_var(--color-line)] outline-none placeholder:text-mute focus:shadow-[inset_0_0_0_2px_var(--color-ink)]" />
        <p className="mt-1 text-[12px] text-mute">Saved in the audit log with your name.</p>
        {after && ok && (
          <div className="mt-3 rounded-xl bg-tile px-3 py-2.5 text-[13px]" data-testid="reverse-preview">
            <div className="flex justify-between"><span className="text-body">Paid on this bill</span><b className="font-tight font-semibold tabular-nums">{rupees(after.paidBefore, cur)} → {rupees(after.paid, cur)}</b></div>
            <div className="flex justify-between"><span className="text-body">Balance due</span><b className="font-tight font-semibold tabular-nums text-amber-text">{rupees(after.dueBefore, cur)} → {rupees(after.due, cur)}</b></div>
          </div>
        )}
        {failure && <Failure failure={failure} onReread={onReread} />}
        {rereadNote && <p className="mt-2 text-[12.5px] text-body" role="status">{rereadNote}</p>}
      </div>
    );
  })();

  let footer = null;
  if (step === 'pick') {
    footer = <><Button variant="secondary" onClick={onCancel}>Cancel</Button><Button variant="dark" disabled={!chosenId} onClick={onContinue}>Continue</Button></>;
  } else if (step === 'form') {
    footer = (
      <div className="!flex-none flex w-full items-center gap-2">
        <span className="flex-1 text-[12.5px] text-mute">{String(reason).trim() ? '' : 'Add a reason to continue'}</span>
        <Button variant="secondary" onClick={onCancel}>Cancel</Button>
        <Button variant="dark" disabled={!ok} onClick={onReview}>{ok ? `Review ${rupees(amt, cur)}` : 'Review'}</Button>
      </div>
    );
  } else if (step === 'confirm') {
    footer = (
      <div className="!flex-none flex w-full items-center gap-2">
        <button type="button" onClick={onBack} disabled={sending || backDisabled} className="mr-auto text-[12.5px] text-body hover:text-ink disabled:cursor-default disabled:opacity-40 disabled:hover:text-body">← Back to edit</button>
        <Button variant="secondary" onClick={onCancel} data-autofocus>Cancel</Button>
        {/* Enter never fires this: it takes a click (or Space). Hidden while the last send is unconfirmed, until Re-read is pressed. */}
        {!confirmHidden && (
          <Button variant="destructive" disabled={sending} data-testid="reverse-confirm"
            onKeyDown={(e) => { if (e.key === 'Enter') e.preventDefault(); }}
            onClick={onConfirm}>{sending ? 'Reversing…' : `${resend ? 'Send again' : 'Reverse'} ${rupees(amt, cur)}`}</Button>
        )}
      </div>
    );
  } else {
    footer = <Button variant="secondary" onClick={onCancel}>Close</Button>;
  }

  return (
    <Dialog open onClose={sending ? () => {} : onCancel} width={480}
      title={step === 'confirm' ? `Reverse ${rupees(amt, cur)} of this collection?` : 'Reverse collection'}
      subtitle={step === 'confirm' && collection ? `${sale.ref} · ${sale.clientName} · Collected ${collectionWhen(collection.row)}` : subtitle}
      footer={footer}>
      {body}
    </Dialog>
  );
}

function Failure({ failure, onReread }) {
  if (failure.kind === 'unconfirmed') {
    return (
      <div role="alert" data-testid="reverse-unconfirmed" className="mt-3 rounded-xl bg-amber-soft px-3 py-2.5 text-[12.5px] text-amber-text">
        <b className="block font-tight font-semibold">We could not confirm this reversal.</b>
        <span className="block">Check the bill before trying again. It may have gone through.</span>
        <button type="button" onClick={onReread} className="mt-1 font-tight font-semibold underline underline-offset-2">Re-read the bill</button>
      </div>
    );
  }
  return (
    <div role="alert" data-testid="reverse-refused" className="mt-3 rounded-xl bg-bad-soft px-3 py-2.5 text-[12.5px] text-bad-text">
      <b className="block font-tight font-semibold">Not reversed</b>
      <span className="block break-words">{failure.text}</span>
    </div>
  );
}

/**
 * The stateful dialog. Mounted once per opening (the provider keys it), so the
 * operation id made here is the dialog's own: kept across a resend, new for a
 * new opening. Step, chosen collection and amount are derived from the rows
 * unless the person has chosen otherwise (no effects setting state).
 */
export default function ReverseCollectionDialog({
  tenantId, saleId, sale, clientName, cur = '₹', collectionId = null, amount = null, why = null,
  onClose, onDone, onMissing, reread,
}) {
  const [session] = useState(() => newReverseSession());
  const [rows, setRows] = useState(null);
  const [loadError, setLoadError] = useState(null);
  const [chosenSel, setChosenSel] = useState(null);   // null = automatic
  const [stepSel, setStepSel] = useState(null);       // null = automatic
  const [amountSel, setAmountSel] = useState(null);   // null = the default
  const [reason, setReason] = useState('');
  const [failure, setFailure] = useState(null);
  const [rereadNote, setRereadNote] = useState('');
  const [sending, setSending] = useState(false);
  const [frozen, setFrozen] = useState(null);         // what was sent, while the answer is unconfirmed
  const [rereadPressed, setRereadPressed] = useState(false);
  const [resendDead, setResendDead] = useState(false);   // the server answered no: nothing left to send again
  const inFlight = useRef(false);

  const load = useCallback(async () => {
    const { data, error } = await supabase.from('account_transactions').select('*')
      .eq('tenant_id', tenantId).eq('ref_type', 'SALE').eq('ref_id', saleId);
    if (error) { console.error('[reverse] cash rows read failed:', error); setLoadError(error); return null; }
    setLoadError(null); setRows(data || []);
    return data || [];
  }, [tenantId, saleId]);
  useEffect(() => {
    let alive = true;
    supabase.from('account_transactions').select('*')
      .eq('tenant_id', tenantId).eq('ref_type', 'SALE').eq('ref_id', saleId)
      .then(({ data, error }) => {
        if (!alive) return;
        if (error) { console.error('[reverse] cash rows read failed:', error); setLoadError(error); return; }
        setLoadError(null); setRows(data || []);
      });
    return () => { alive = false; };
  }, [tenantId, saleId]);

  const money = useMemo(() => (rows ? billMoney(rows, saleId) : null), [rows, saleId]);
  const open = money?.open || [];
  const preset = collectionId ? open.find((c) => c.row.id === collectionId) : null;
  const autoPick = preset || (open.length === 1 ? open[0] : null);
  const chosen = (chosenSel && open.find((c) => c.row.id === chosenSel)) || autoPick || null;
  const autoStep = !money ? 'loading' : open.length === 0 ? 'empty' : autoPick ? 'form' : 'pick';
  const step = stepSel && (stepSel === 'pick' || stepSel === 'error' || chosen) ? stepSel : autoStep;
  // An amount from the edit card applies to whichever collection is chosen (never above what is left).
  const defaultAmount = chosen ? defaultReverseAmount(amount, chosen.left) : '';
  const amountText = amountSel ?? defaultAmount;

  const total = Number(sale?.totalAmount) || 0;
  const paid = Number(sale?.paidAmount) || 0;
  const sentenceFor = (text) => {
    const w = confirmWords({ amount: text, total, paid, account: chosen ? methodWords(chosen.row.mode) : 'Cash', clientName, cur });
    return { amountText: text, reason, confirmSentence: w.sentence, clientLine: w.clientLine };
  };
  const live = sentenceFor(amountText);
  const shown = frozen || live;          // after an unconfirmed send the preview does not move
  const amt = Number(shown.amountText) || 0;
  const aft = afterReversal({ total, paid, amount: Number(amountText) || 0 });
  const after = { ...aft, paidBefore: paid, dueBefore: Math.max(0, Math.round((total - paid) * 100) / 100) };

  const reRead = async () => {
    setRereadNote(''); setRereadPressed(true);
    const before = chosen ? chosen.reversed : 0;
    const data = await load();
    await reread?.();
    if (!data) { setRereadNote('Could not read the bill again. Check your connection, then re-read.'); return; }
    const now = billMoney(data, saleId).collections.find((c) => c.row.id === chosen?.row.id);
    if (now && now.reversed > before) {
      onDone({ reversed: now.reversed - before, collection: now.row, fromReread: true });
    } else {
      setRereadNote('The reversal does not show on the bill yet. Sending it again is safe: it cannot be applied twice.');
    }
  };

  const confirm = async () => {
    if (inFlight.current || !chosen) return;
    inFlight.current = true; setSending(true); setFailure(null); setRereadNote('');
    const sent = sentenceFor(amountText);
    const out = await sendReversal(session, { saleId, collectionId: chosen.row.id, amount: Number(amountText), reason }, { cur, left: chosen.left });
    inFlight.current = false; setSending(false);
    if (out.kind === 'done') { onDone({ ...out.data, collection: chosen.row, reversed: out.data.reversed ?? Number(amountText) }); return; }
    if (out.kind === 'missing') { onMissing?.(); setStepSel('error'); setFailure({ kind: 'refused', text: 'Reversing a collection is not switched on for your books yet.' }); return; }
    if (out.kind === 'unconfirmed') { setFrozen(sent); setRereadPressed(false); setFailure({ kind: 'unconfirmed', error: out.error }); return; }
    // A refusal is the server's answer: what is on screen may be stale, so re-read it too.
    setFailure({ kind: 'refused', text: out.text });
    if (frozen && !canSendAgain(out.kind)) setResendDead(true);
    // After an unconfirmed send this opening stays locked on that amount: no way back to the form.
    if (!frozen && ['REVERSE_MORE_THAN_LEFT', 'NOTHING_TO_REVERSE', 'NOT_A_COLLECTION', 'BILL_NOT_LIVE'].includes(out.hint)) { setStepSel('form'); load(); reread?.(); }
  };

  if (loadError && !rows) {
    return <ReverseCollectionView sale={{ ref: sale?.ref || saleId, clientName }} cur={cur} step="error" onCancel={onClose}
      failure={{ kind: 'refused', text: `The bill's cash rows could not be read: ${loadError.message || loadError}` }} />;
  }
  const tillRow = money?.till?.[0] || null;
  const pending = !!frozen && !rereadPressed;   // sent, no answer, not yet re-read
  return (
    <ReverseCollectionView
      sale={{ ref: sale?.ref || saleId, clientName: clientName || 'Walk-in' }} cur={cur} why={why}
      step={step} choices={open} chosenId={chosen?.row.id || null}
      onChoose={(id) => { setChosenSel(id); setAmountSel(null); }}
      onContinue={() => setStepSel('form')}
      till={money && open.length > 1 ? { amount: money.tillTotal, when: tillRow ? collectionWhen(tillRow) : 'At the till' } : null}
      collection={chosen} amountText={step === 'confirm' ? shown.amountText : amountText}
      onAmount={(v) => { setAmountSel(v); setFailure(null); }}
      reason={step === 'confirm' && frozen ? frozen.reason : reason} onReason={(v) => { setReason(v); setFailure(null); }}
      after={after} confirmSentence={shown.confirmSentence} clientLine={shown.clientLine}
      warning={step === 'confirm' && chosen ? <LowBalanceWarning tenantId={tenantId} row={chosen.row} amount={amt} cur={cur} /> : null}
      failure={failure} rereadNote={rereadNote} sending={sending}
      confirmHidden={pending || resendDead} backDisabled={!!frozen} resend={!!frozen}
      onReview={() => { setFailure(null); setRereadNote(''); setFrozen(null); setStepSel('confirm'); }}
      onBack={() => { setFailure(null); setFrozen(null); setStepSel('form'); }}
      onCancel={onClose} onConfirm={confirm} onReread={reRead} />
  );
}
