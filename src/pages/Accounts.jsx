import React, { useEffect, useMemo, useState } from 'react';
import { Plus, ArrowRightLeft, ArrowUpRight, ArrowDownLeft, Pencil, Wallet, AlertTriangle, X } from 'lucide-react';
import { useAuth } from '../context/AuthContext';
import { useTenant } from '../context/TenantContext';
import { useNotifications } from '../context/NotificationContext';
import { useAccounts, loanStats, undoableEmi } from '../hooks/useAccounts';
import { canPayLoanEmi, deleteBlockedReason } from '../lib/loanEmiAccess';
import { loanPayKeys } from '../lib/loanPayKeys';
import { cn, formatDate, generateUUID } from '../lib/utils';
import {
  inr, visibleAccounts, upiHandlesFor, mergedBalance, totalBalance, linkedUpiIds, ledgerRows,
  accountSubline, LEDGER_FILTERS,
  refTypeLabel,
} from '../lib/accountsView';
import { Button } from '../components/ui/button';
import { CloseButton } from '../components/ui/SidePanel';
import { Pill } from '../components/payroll/parts';
import WriteFailure from '../components/invoices/WriteFailure';
import { AccountIcon, Chips } from '../components/accounts/parts';
import { NeedsInternetPage } from '../components/ui/NeedsInternet';
import { HeldButton } from '../components/UpdatingState';
import { useOnline, useRefill } from '../hooks/useNeedsInternet';
import { WORDS, readState, unavailable, accountsFailedText } from '../lib/needsInternet';
import {
  AddAccountDialog, EditAccountDialog, TransferDialog, EntryDialog, PayEmiDialog,
} from '../components/accounts/AccountDialogs';

/**
 * Cash and Bank (web redesign, approved mockups accounts-01 to 13).
 *
 * What the cards and the ledger show is lib/accountsView; every save goes
 * through useAccounts exactly as before (this page adds no writes). A failed
 * save stays in its dialog with the real reason.
 *
 * Balances need the internet (approved offline-message boards A, D, E): when
 * the ledger cannot be read the content area says so instead of a total, the
 * cards or a zero. Offline it waits and fills in by itself when the internet
 * returns; online but failed it says so with Try again and the real reason.
 * Transfer is held offline (it starts from the balances); Add account still
 * works, it is kept on this computer and sent later.
 */
const Accounts = () => {
  const { currentTenantId } = useTenant();
  const { currentUser } = useAuth() || {};
  const { addNotification } = useNotifications();
  // Pay EMI / Undo only for logins the server accepts (is_owner_or_daybook_editor).
  const canEmi = canPayLoanEmi(currentUser);
  const {
    accounts, txns, balances, loading, error, ledgerError, ledgerLoading, refetch,
    createAccount, updateAccount, removeAccount, setDefaultAccount, addTxn, transfer, loanPayments, payEMI, reverseEMI,
  } = useAccounts(currentTenantId);

  const [modal, setModal] = useState(null);       // 'add' | 'txn' | 'transfer' | null
  const [editAcc, setEditAcc] = useState(null);
  const [emiFor, setEmiFor] = useState(null);
  const [paying, setPaying] = useState(false);    // Pay was pressed, no answer yet
  const openEmi = (loan) => { loanPayKeys.open(loan.id, loanPayments?.[loan.id]); setEmiFor(loan); };
  // A payment whose answer was lost turned up in a re-read: this dialog's
  // payment is done. Left open, its Pay button would pay a second time.
  useEffect(() => {
    if (!emiFor || paying) return;
    const row = loanPayKeys.recorded(emiFor.id, loanPayments?.[emiFor.id]);
    if (!row) return;
    const from = accounts.find((a) => a.id === row.account_id)?.name;
    addNotification(`This payment was recorded: ${inr(row.amount)}${from ? ` from ${from}` : ''}.`, 'success', 15000);
    setEmiFor(null);
  }, [emiFor, paying, loanPayments, accounts, addNotification]);
  // "Undo this payment": the EMI being undone, and one key for this undo
  // (a retry after a lost answer is the same undo, not a second one).
  // A refused undo keeps its reason here, shown in the undo bar.
  const [undoing, setUndoing] = useState(null);   // { emi, key, busy, error }
  const [active, setActiveRaw] = useState(null);  // account id whose ledger is open
  const [ledgerFilter, setLedgerFilter] = useState('ALL');
  const [failure, setFailure] = useState(null);   // a failed Set as default
  // Another loan (or none) opened: an undo asked for on the last one is dropped.
  const setActive = (id) => { setActiveRaw(id); setUndoing(null); };

  const cards = useMemo(() => visibleAccounts(accounts), [accounts]);
  const handles = useMemo(() => upiHandlesFor(accounts), [accounts]);
  const total = useMemo(() => totalBalance(accounts, balances), [accounts, balances]);
  const linkedIds = useMemo(() => linkedUpiIds(accounts, active), [accounts, active]);
  const rows = useMemo(() => ledgerRows(txns, active, linkedIds, ledgerFilter), [txns, active, linkedIds, ledgerFilter]);
  const activeAcc = accounts.find((a) => a.id === active);
  const statsOf = (a) => loanStats(a, loanPayments?.[a.id] || []);
  const activeLoan = activeAcc?.type === 'LOAN' ? statsOf(activeAcc) : null;
  const lastEmi = activeLoan ? undoableEmi(loanPayments?.[activeAcc.id] || []) : null;
  const runUndo = async () => {
    if (!undoing || undoing.busy) return;
    setUndoing((u) => ({ ...u, busy: true, error: null }));
    let res;
    try { res = await reverseEMI({ emiId: undoing.emi.id, key: undoing.key }); } catch (err) { res = { error: err }; }
    if (res?.error) {
      console.error('[accounts] undo EMI failed', res.error);
      // Next to the undo bar, with the server's own sentence.
      setUndoing((u) => (u ? { ...u, busy: false, error: res.error } : u));
      return;
    }
    addNotification('Payment undone', 'success');
    setUndoing(null);
  };
  const bal = (id) => mergedBalance(id, accounts, balances);

  const online = useOnline();
  const ledger = readState({ error: ledgerError, loading: ledgerLoading, online });
  // No balance to show: the whole content area says why (A offline, D failed).
  const noLedger = unavailable(ledger) || ledger === 'getting';
  const refilled = useRefill(ledger, WORDS.cash.label);
  const transferHeld = ledger === 'offline' || ledger === 'getting';

  const openLedger = (id) => { setActive(id); setLedgerFilter('ALL'); };
  const reread = () => refetch?.();
  const done = (res, word) => {
    if (res?.error) return res;
    addNotification(word, 'success');
    // Something to know about a write that did land (payEMI: an earlier try
    // of this payment was already recorded): say so.
    if (res?.warning) addNotification(res.warning, 'warning', 15000);
    return res;
  };

  const makeDefault = async (a) => {
    setFailure(null);
    let res;
    try { res = await setDefaultAccount(a.id); } catch (err) { res = { error: err }; }
    if (res?.error) { console.error('[accounts] set default failed', res.error); setFailure(res.error); return; }
    addNotification(`${a.name} set as default ${a.type.toLowerCase()}`, 'success');
  };

  let body;
  if (noLedger) {
    // Before the accounts list's own error: with no internet both reads miss,
    // and that is "needs internet", not a fault.
    body = (
      <NeedsInternetPage className="m-rise" state={ledger} error={ledgerError} onRetry={refetch}
        words={{ ...WORDS.accounts, failedText: accountsFailedText(ledgerError) }} />
    );
  } else if (error && !loading) {
    // An error must not read as "still loading": the desktop app once sat on
    // "Loading accounts…" forever when the fetch failed.
    body = (
      <div className="m-rise px-5 py-14 text-center" style={{ '--i': 2 }}>
        <div className="mx-auto mb-3 grid h-12 w-12 place-items-center rounded-[14px] bg-bad-soft text-bad-text"><AlertTriangle size={22} strokeWidth={1.8} /></div>
        <h3 className="font-tight text-[16px] font-semibold text-bad-text">Could not load accounts</h3>
        <p className="mt-1 text-[13px] text-body break-words">{error.message || String(error)}</p>
        <Button variant="outline" size="sm" className="mt-3.5" onClick={refetch}>Try again</Button>
      </div>
    );
  } else if (loading) {
    body = <div className="py-16 text-center text-[13px] font-medium text-mute animate-pulse">Loading accounts…</div>;
  } else if (accounts.length === 0) {
    body = (
      <div className="m-rise px-5 py-14 text-center" style={{ '--i': 2 }}>
        <div className="mx-auto mb-3 grid h-12 w-12 place-items-center rounded-[14px] bg-tile text-mute"><Wallet size={22} strokeWidth={1.8} /></div>
        <h3 className="font-tight text-[16px] font-semibold text-ink">No accounts yet.</h3>
        <p className="mt-1 text-[13px] text-body">Add a Cash, Bank or Loan account to track money.</p>
      </div>
    );
  } else {
    body = (
      <div className={cn('m-rise grid gap-3 rounded-[14px] sm:grid-cols-2 lg:grid-cols-3', refilled && 'ni-refill')} style={{ '--i': 2 }}>
        {cards.map((a) => {
          const isLoan = a.type === 'LOAN';
          const ls = isLoan ? statsOf(a) : null;
          const ups = handles[a.id];
          const sub = isLoan ? '' : accountSubline(a);
          return (
            <div key={a.id} className={cn('flex flex-col rounded-[14px] border bg-surface p-4 transition-shadow duration-(--dur-press)',
              active === a.id ? 'border-transparent shadow-[inset_0_0_0_2px_var(--color-amber)]' : 'border-line')}>
              <button type="button" onClick={() => openLedger(a.id)} aria-pressed={active === a.id}
                aria-label={`${a.name}: show ${isLoan ? 'repayment history' : 'ledger'}`} className="w-full text-left">
                <span className="flex items-center gap-2">
                  <AccountIcon type={a.type} />
                  <b className="min-w-0 truncate font-tight text-[14px] font-semibold text-ink">{a.name}</b>
                  <span className="flex-1" />
                  {a.is_default && !isLoan && <Pill tone="warn" small>Default</Pill>}
                  <span className="font-tight text-[10.5px] font-semibold tracking-[0.06em] text-mute">{a.type}</span>
                </span>
                {isLoan ? (
                  <>
                    <span className="mt-3 block font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">Outstanding</span>
                    <span className="mt-0.5 block font-tight text-[22px] font-semibold tracking-[-0.02em] tabular-nums text-bad-text">{inr(ls.outstanding)}</span>
                    <small className="mt-0.5 block text-[12.5px] text-mute">EMI {inr(ls.emi)} · {ls.paid}/{ls.total} paid · {a.loan_rate}% p.a.</small>
                  </>
                ) : (
                  <>
                    <span className="mt-3 block font-tight text-[22px] font-semibold tracking-[-0.02em] tabular-nums text-ink">{inr(bal(a.id))}</span>
                    {sub && <small className="mt-0.5 block text-[12.5px] text-mute">{sub}</small>}
                    {ups?.length > 0 && (
                      <span className="mt-1.5 flex flex-wrap gap-1">{ups.map((h) => <Pill key={h} small>{h}</Pill>)}</span>
                    )}
                  </>
                )}
              </button>
              <div className="mt-auto flex gap-2 pt-3.5">
                {isLoan ? (
                  ls.outstanding > 0 && canEmi && <Button variant="dark" size="xs" className="flex-1" onClick={() => openEmi(a)}>Pay EMI {inr(ls.emi)}</Button>
                ) : (
                  <>
                    {!a.is_default && <Button variant="outline" size="xs" className="flex-1" onClick={() => makeDefault(a)}>Set as default</Button>}
                    <Button variant="outline" size="xs" className={cn(a.is_default && 'flex-1', '[&_svg]:size-[13px]')}
                      aria-label="Edit account" title="Edit account" onClick={() => setEditAcc(a)}>
                      <Pencil />{a.is_default && 'Edit'}
                    </Button>
                  </>
                )}
              </div>
            </div>
          );
        })}
      </div>
    );
  }

  return (
    <div className="flex flex-col pb-16">
      <div className="m-rise mb-4 flex flex-wrap items-start gap-3">
        <div>
          <h1 className="font-tight text-[22px] font-semibold leading-[1.15] tracking-[-0.02em] text-ink">Cash &amp; bank</h1>
          <p className="mt-[3px] text-[13px] text-body">Accounts, balances and money movement</p>
        </div>
        <div className="flex-1" />
        <div className="flex items-center gap-2">
          <HeldButton held={transferHeld} reason={WORDS.accounts.transferHeld}>
            <Button variant="outline" size="sm" onClick={() => setModal('transfer')}>{!transferHeld && <ArrowRightLeft />} Transfer</Button>
          </HeldButton>
          <Button size="sm" onClick={() => setModal('add')}><Plus /> Add account</Button>
        </div>
      </div>

      {ledger === 'ok' && (
        <div className={cn('m-rise mb-4 flex items-baseline gap-3 rounded-[14px] border border-line px-[18px] py-4', refilled && 'ni-refill')} style={{ '--i': 1 }}>
          <span className="font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">Total balance</span>
          <b className="ml-auto font-tight text-[26px] font-semibold tracking-[-0.02em] tabular-nums text-ink">{inr(total)}</b>
        </div>
      )}

      {failure && (
        <div className="mb-3 flex items-start gap-2">
          <WriteFailure error={failure} noun="change" onReread={() => { setFailure(null); reread(); }} className="flex-1" />
          <Button variant="secondary" size="icon-sm" aria-label="Dismiss" onClick={() => setFailure(null)}><X /></Button>
        </div>
      )}

      {body}

      {active && activeAcc && !noLedger && (
        <section className="m-rise mt-4 overflow-hidden rounded-[14px] border border-line bg-surface" aria-label={`${activeAcc.name} ${activeLoan ? 'repayment history' : 'ledger'}`}>
          <div className="flex items-center gap-2.5 px-4 pt-3.5 pb-3">
            <h3 className="min-w-0 truncate font-tight text-[15px] font-semibold text-ink">{activeAcc.name} · {activeLoan ? 'repayment history' : 'ledger'}</h3>
            <span className="flex-1" />
            <b className={cn('font-tight text-[16px] font-semibold tabular-nums', activeLoan ? 'text-bad-text' : 'text-ink')}>
              {activeLoan ? inr(activeLoan.outstanding) : inr(bal(active))}
            </b>
            {!activeLoan && <Button variant="outline" size="xs" className="ml-1.5 [&_svg]:size-[13px]" onClick={() => setModal('txn')}><Plus /> Entry</Button>}
            {activeLoan && activeLoan.outstanding > 0 && canEmi && <Button variant="dark" size="xs" className="ml-1.5" onClick={() => openEmi(activeAcc)}>Pay</Button>}
            <CloseButton onClick={() => setActive(null)} />
          </div>

          {activeLoan ? (
            <>
              <div className="grid grid-cols-3 border-t border-line text-center">
                {[['EMI', inr(activeLoan.emi), ''], ['Interest paid', inr(activeLoan.interestPaid), 'text-amber-text'], ['Paid', `${activeLoan.paid}/${activeLoan.total}`, '']].map(([k, v, c]) => (
                  <div key={k} className="px-4 py-2.5 [&+&]:border-l [&+&]:border-line">
                    <small className="block font-tight text-[10.5px] font-semibold uppercase tracking-[0.06em] text-mute">{k}</small>
                    <b className={cn('font-tight text-[14.5px] font-semibold tabular-nums', c)}>{v}</b>
                  </div>
                ))}
              </div>
              <div className="max-h-[420px] overflow-auto border-t border-line">
                <table className="w-full text-[13.5px]">
                  <thead>
                    <tr className="bg-tile text-left font-tight text-[12px] font-semibold text-mute">
                      <th className="px-4 py-2.5 font-semibold">Date</th>
                      <th className="px-4 py-2.5 font-semibold">#</th>
                      <th className="px-4 py-2.5 text-right font-semibold">Interest</th>
                      <th className="px-4 py-2.5 text-right font-semibold">Principal</th>
                      <th className="px-4 py-2.5 text-right font-semibold">Balance</th>
                    </tr>
                  </thead>
                  <tbody className="tabular-nums">
                    {activeLoan.rows.length === 0 && <tr><td colSpan={5} className="px-4 py-7 text-center text-[13px] text-body">No repayments yet.</td></tr>}
                    {activeLoan.rows.map((p, i) => (
                      <tr key={p.id} className="border-t border-sep">
                        <td className="whitespace-nowrap px-4 py-2.5 text-ink-2">{formatDate(p.date)}</td>
                        <td className="px-4 py-2.5"><b className="font-tight font-semibold">{inr(p.amount)}</b> <small className="text-[12px] text-mute">#{i + 1}</small></td>
                        <td className="px-4 py-2.5 text-right text-amber-text">{inr(p.interest)}</td>
                        <td className="px-4 py-2.5 text-right text-good-text">{inr(p.principal)}</td>
                        <td className="px-4 py-2.5 text-right text-ink-2">
                          {inr(p.balanceAfter)}
                          {canEmi && lastEmi && p.id === lastEmi.id && (
                            <Button variant="outline" size="xs" className="ml-2" disabled={!!undoing}
                              onClick={() => setUndoing({ emi: p, key: generateUUID(), busy: false })}>Undo this payment</Button>
                          )}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
              {undoing && (
                <div role="alertdialog" aria-label="Undo this payment" className="flex flex-wrap items-center gap-2.5 border-t border-line bg-tile px-4 py-3 text-[13px]">
                  <span className="min-w-0 flex-1 text-ink-2">
                    Undo the {inr(undoing.emi.amount)} payment of {formatDate(undoing.emi.date)}? The payment and its interest expense are both removed, and the loan balance goes back.
                  </span>
                  <Button variant="secondary" size="xs" disabled={undoing.busy} onClick={() => setUndoing(null)}>Keep it</Button>
                  <Button variant="dark" size="xs" disabled={undoing.busy} onClick={runUndo}>{undoing.busy ? 'Undoing…' : 'Undo payment'}</Button>
                  {undoing.error && (
                    <WriteFailure error={undoing.error} noun="undo" onReread={() => { setUndoing(null); reread(); }} className="basis-full" />
                  )}
                </div>
              )}
            </>
          ) : (
            <>
              {linkedIds.length > 0 && (
                <Chips ariaLabel="Show entries" className="px-4 pb-2.5" items={LEDGER_FILTERS} value={ledgerFilter} onChange={setLedgerFilter} />
              )}
              {rows.length === 0 ? (
                <p className="px-7 py-7 text-center text-[13px] text-body">No transactions yet.</p>
              ) : (
                <ul className="max-h-[520px] overflow-auto">
                  {rows.map((t) => {
                    const isIn = t.direction === 'IN';
                    return (
                      <li key={t.id} className="flex items-center gap-3 border-t border-sep px-4 py-[11px]">
                        <span aria-hidden="true" className={cn('grid h-[30px] w-[30px] shrink-0 place-items-center rounded-[9px]', isIn ? 'bg-good-soft text-good-text' : 'bg-bad-soft text-bad-text')}>
                          {isIn ? <ArrowDownLeft size={14} strokeWidth={2.2} /> : <ArrowUpRight size={14} strokeWidth={2.2} />}
                        </span>
                        <div className="min-w-0">
                          <b className="flex flex-wrap items-center gap-1.5 font-tight text-[13.5px] font-semibold text-ink">
                            <span className="min-w-0 break-words">{t.note || refTypeLabel(t.ref_type)}</span>
                            {t.isUpi && <Pill small>UPI</Pill>}
                          </b>
                          <small className="block text-[12px] text-mute">{formatDate(t.date)} · {refTypeLabel(t.ref_type)}</small>
                        </div>
                        <span className="flex-1" />
                        <b className={cn('whitespace-nowrap font-tight text-[13.5px] font-semibold tabular-nums', isIn ? 'text-good-text' : 'text-bad-text')}>
                          {isIn ? '+' : '−'}{inr(t.amount)}
                        </b>
                      </li>
                    );
                  })}
                </ul>
              )}
            </>
          )}
        </section>
      )}

      {modal === 'add' && (
        <AddAccountDialog open accounts={accounts} onClose={() => setModal(null)} onReread={reread}
          onSave={async (a) => {
            const res = done(await createAccount(a), 'Account added');
            if (!res?.error) setModal(null);
            return res;
          }} />
      )}

      {editAcc && (
        <EditAccountDialog key={editAcc.id} account={editAcc} accounts={accounts} onClose={() => setEditAcc(null)} onReread={reread}
          deleteBlocked={deleteBlockedReason(editAcc, loanPayments?.[editAcc.id])}
          onSave={async (patch) => {
            const res = done(await updateAccount(editAcc.id, patch), 'Account updated');
            if (!res?.error) setEditAcc(null);
            return res;
          }}
          onDelete={async () => {
            const res = done(await removeAccount(editAcc.id), 'Account deleted');
            if (!res?.error) { if (active === editAcc.id) setActive(null); setEditAcc(null); }
            return res;
          }} />
      )}

      {modal === 'txn' && activeAcc && (
        <EntryDialog open accountName={activeAcc.name} onClose={() => setModal(null)} onReread={reread}
          onSave={async (t) => {
            const res = done(await addTxn({ ...t, account_id: active }), 'Entry added');
            if (!res?.error) setModal(null);
            return res;
          }} />
      )}

      {modal === 'transfer' && !transferHeld && (
        <TransferDialog open accounts={accounts} onClose={() => setModal(null)} onReread={reread}
          onSave={async (t) => {
            const res = done(await transfer(t), 'Transfer done');
            if (!res?.error) setModal(null);
            return res;
          }} />
      )}

      {emiFor && (
        <PayEmiDialog key={emiFor.id} loan={emiFor} accounts={accounts.filter((a) => a.type !== 'LOAN')} stats={statsOf(emiFor)}
          onClose={() => setEmiFor(null)} onReread={reread}
          onSave={async (fromAccountId, amount) => {
            // One id until the server has answered: a second press, or the dialog
            // opened again after a lost answer, cannot pay twice.
            const key = loanPayKeys.take(emiFor.id);
            setPaying(true);
            let res;
            try {
              res = await payEMI({ loan: emiFor, fromAccountId, amount, key, resend: loanPayKeys.mayBeSaved(emiFor.id) });
            } catch (err) { res = { error: err }; }
            loanPayKeys.settle(emiFor.id, res?.error);
            setPaying(false);
            if (!res?.error) setEmiFor(null);
            return done(res, 'Payment recorded');
          }} />
      )}
    </div>
  );
};

export default Accounts;
