import { useMemo, useState, useCallback, useRef } from 'react';
import { NO_FRESHNESS, NO_HOLD } from '../lib/moneyGate';
import { useNavigate } from 'react-router-dom';
import { ChevronLeft, Search, CheckCircle2, AlertCircle, X } from 'lucide-react';

import { usePeople } from '../hooks/usePeople';
import { HeldButton, RefreshFailedStrip, SavedTag } from '../components/UpdatingState';
import { useTenant } from '../context/TenantContext';
import { useAuth } from '../context/AuthContext';
import { todayISOInAppTZ, cn } from '../lib/utils';
import { classifyWrite } from '../lib/serverReach';
import { money } from '../lib/clientView';
import { Button } from '../components/ui/button';
import { Input } from '../components/ui/input';
import { Skeleton } from '../components/ui/States';
import { Seg } from '../components/documents/DocParts';
import WriteFailure from '../components/invoices/WriteFailure';
import { Eyebrow } from '../components/payroll/parts';
import { ClientAvatar } from '../components/clients/parts';
import BalanceFigure from '../components/ui/BalanceFigure';
import { balanceState } from '../lib/balanceState';

/**
 * Collect Payments (web redesign, approved mockup clients-13), the page the
 * top bar's "Collect payment" opens: everyone who owes, biggest first, and a
 * collect form that opens in place.
 *
 * Today's rules, unchanged: Cash · Bank · UPI, an amount from 1 up to what
 * the client owes, today's date, a confirm step, and usePeople's
 * recordClientPayment with no invoice ids (settle_client_payment).
 *
 * A client collected from stays in the list, marked, while they still owe
 * anything; they leave when the balance is settled.
 */
const PAYMENT_METHODS = [['CASH', 'Cash'], ['BANK', 'Bank'], ['UPI', 'UPI']];
const METHOD_WORDS = { CASH: 'cash', BANK: 'bank', UPI: 'UPI' };

const r2 = (n) => Math.round(n * 100) / 100;

// Is this row still the one from before the payment? The payment changes the
// client's row on the server, so a row read after it has a newer updated_at.
const fromBefore = (row, taken) => row.updated_at === taken.updatedAt
  && (row.updated_at != null || Number(row.outstanding_balance) === taken.balance);

/**
 * The rows as they stand after this visit's payments. Until the server's row
 * is read again the list can hold the one from before the payment (the
 * device's copy, a failed re-read, a payment waiting to be sent), and that
 * balance would be wrong. Display only; the server's newer row always wins.
 */
function afterVisit(clients, collected) {
  return (clients || []).map((c) => {
    const taken = collected[c.id];
    if (!taken || !fromBefore(c, taken)) return c;
    return { ...c, outstanding_balance: Math.max(0, r2(taken.balance - taken.since)) };
  });
}

/**
 * `unsure` is a payment to this client that could not be confirmed: it may
 * have saved, so closing and opening the form again must not forget it.
 */
function CollectForm({ client, currencySymbol, onCancel, onSubmit, onReread, unsure = null, hold = null, fresh = null }) {
  const [amount, setAmount]         = useState('');
  const [method, setMethod]         = useState('CASH');
  const [notes, setNotes]           = useState('');
  const [submitting, setSubmitting] = useState(false);
  const [failure, setFailure]       = useState(unsure);
  const [confirming, setConfirming] = useState(false);
  const inFlight = useRef(false);

  const parsedAmount = Number.parseFloat(amount);
  const validAmount  =
    Number.isFinite(parsedAmount) &&
    parsedAmount > 0 &&
    parsedAmount <= Number(client.outstanding_balance) + 0.001;
  const unconfirmed = failure && classifyWrite(failure).maySaved;

  const handleReview = useCallback(() => {
    if (!validAmount || unconfirmed) return;
    setFailure(null);
    setConfirming(true);
  }, [validAmount, unconfirmed]);

  const handleConfirm = useCallback(async () => {
    if (!validAmount || submitting || inFlight.current) return;
    inFlight.current = true;
    setSubmitting(true);
    setFailure(null);
    const result = await onSubmit({ clientId: client.id, amount: parsedAmount, method, notes: notes.trim() });
    inFlight.current = false;
    if (!result?.success) {
      setSubmitting(false);
      setConfirming(false);
      setFailure(result?.cause || result?.error || 'The server gave no reason.');
    }
  }, [validAmount, submitting, onSubmit, client.id, parsedAmount, method, notes]);

  const owes = Number(client.outstanding_balance) || 0;
  return (
    <div className="rounded-[14px] bg-surface shadow-[inset_0_0_0_2px_var(--color-ink)]">
      <div className="flex items-center gap-3 rounded-t-[12px] bg-bad-soft px-4 py-3">
        <ClientAvatar name={client.name} />
        <div className="min-w-0 flex-1">
          <b className="block truncate font-tight text-[14px] font-semibold">{client.name}</b>
          {client.phone && <small className="block truncate text-[12px] text-mute tabular-nums">{client.phone}</small>}
        </div>
        <div className="text-right">
          <BalanceFigure amount={owes} cur={currencySymbol} size="header" className={cn(hold?.held && '!text-body')} />
          {hold?.held && <span className="mt-1 block"><SavedTag f={fresh} /></span>}
        </div>
      </div>
      <div className="grid gap-3 border-t border-sep px-4 py-3 sm:grid-cols-[180px_auto_1fr]">
        <div>
          <label htmlFor={`amount-${client.id}`} className="mb-[5px] block text-[12px] font-medium text-ink-2">Amount</label>
          <div className="flex h-10 items-center gap-1.5 rounded-[10px] px-3 shadow-[inset_0_0_0_1px_var(--color-line)] focus-within:shadow-[inset_0_0_0_2px_var(--color-ink)]">
            <span className="font-tight text-[15px] text-mute">{currencySymbol}</span>
            <input id={`amount-${client.id}`} type="number" inputMode="decimal" min="0" step="0.01" autoFocus
              value={amount} disabled={confirming}
              onChange={e => setAmount(e.target.value)}
              onKeyDown={e => { if (e.key === 'Enter') handleReview(); }}
              className="w-full bg-transparent font-tight text-[17px] font-semibold tabular-nums outline-none" placeholder="0" />
          </div>
          <span className={cn('mt-1 flex items-center gap-1 text-[12px]', amount !== '' && !validAmount ? 'text-bad-text' : 'text-mute')}>
            {amount !== '' && !validAmount && <AlertCircle size={13} />}
            Between {currencySymbol}1 and {money(owes, currencySymbol)}
          </span>
          {validAmount && (
            <span data-testid="still-owes" className={cn('mt-1 block text-[12.5px] font-medium tabular-nums', balanceState(owes - parsedAmount).state === 'owes' ? 'text-bad-text' : 'text-good-text')}>
              {balanceState(owes - parsedAmount).state === 'owes'
                ? `Still owes you after this ${money(owes - parsedAmount, currencySymbol)}`
                : 'Settled after this'}
            </span>
          )}
        </div>
        <div>
          <span className="mb-[5px] block text-[12px] font-medium text-ink-2">Paid by</span>
          <Seg value={method} onChange={(v) => !confirming && setMethod(v)} options={PAYMENT_METHODS} ariaLabel="Paid by" />
        </div>
        <label className="block">
          <span className="mb-[5px] block text-[12px] font-medium text-ink-2">Notes</span>
          <Input id={`notes-${client.id}`} value={notes} disabled={confirming}
            onChange={e => setNotes(e.target.value)}
            onKeyDown={e => { if (e.key === 'Enter') handleReview(); }}
            placeholder="Optional reference" />
        </label>
      </div>
      {failure && (
        <div className="px-4 pb-3">
          <WriteFailure error={failure} noun="payment" onReread={onReread ? async () => { await onReread(); setFailure(null); onCancel(); } : undefined} />
        </div>
      )}
      {confirming ? (
        <div className="flex flex-wrap items-center gap-2.5 rounded-b-[14px] bg-amber-soft px-4 py-3">
          <div className="min-w-0 flex-1">
            <Eyebrow className="text-amber-text">Confirm payment</Eyebrow>
            <b className="block font-tight text-[15px] font-semibold tabular-nums">{money(parsedAmount, currencySymbol, { paise: 'always' })} by {METHOD_WORDS[method] || method}</b>
            <small className="text-[12.5px] text-body">from {client.name}</small>
          </div>
          <Button variant="secondary" onClick={() => setConfirming(false)} disabled={submitting} className="bg-surface">Edit</Button>
          <HeldButton held={!!hold?.held} reason={hold?.reason}>
            <Button onClick={handleConfirm} disabled={submitting}>{submitting ? 'Recording…' : <><CheckCircle2 /> Confirm {money(parsedAmount, currencySymbol)}</>}</Button>
          </HeldButton>
        </div>
      ) : (
        <div className="flex items-center gap-2 border-t border-sep px-4 py-3">
          <HeldButton held={!!hold?.held} reason={hold?.reason} inlineReason className="flex-1">
            <Button onClick={handleReview} disabled={!validAmount || unconfirmed} className="w-full"><CheckCircle2 /> Record payment</Button>
          </HeldButton>
          <Button variant="secondary" onClick={onCancel}>Cancel</Button>
        </div>
      )}
    </div>
  );
}

function DueRow({ client, currencySymbol, onExpand, collected = 0 }) {
  return (
    <div className="flex items-center gap-3 rounded-[14px] border border-line bg-surface px-4 py-3">
      <ClientAvatar name={client.name} />
      <div className="min-w-0 flex-1">
        <b className="block truncate font-tight text-[14px] font-semibold">{client.name}</b>
        {client.phone && <small className="block truncate text-[12px] text-mute tabular-nums">{client.phone}</small>}
        {collected > 0 && (
          <small className="flex items-center gap-1 text-[12px] font-medium text-good-text tabular-nums">
            <CheckCircle2 size={13} className="shrink-0" /> {money(collected, currencySymbol)} collected on this visit
          </small>
        )}
      </div>
      <BalanceFigure amount={client.outstanding_balance} cur={currencySymbol} size="row" />
      <Button variant="secondary" size="xs" onClick={() => onExpand(client.id)}>Collect</Button>
    </div>
  );
}

export default function CashCollection() {
  const navigate = useNavigate();
  const { currentTenantId, businessProfile } = useTenant();
  const { hasPermission } = useAuth();
  const { clients, recordClientPayment, refetch, loading, freshness = NO_FRESHNESS, moneyHold = NO_HOLD } = usePeople(currentTenantId);

  const currencySymbol = businessProfile?.currencySymbol || '₹';
  const today          = todayISOInAppTZ();
  const canCollect     = hasPermission ? hasPermission('clients', 'edit') : true;

  const [search, setSearch]         = useState('');
  const [expandedId, setExpandedId] = useState(null);
  // { [clientId]: { id, name, amount, updatedAt, balance, since } }: amount is
  // the visit's total; balance and updatedAt are the client's row when it was
  // taken, and since is what was collected on top of that row.
  const [collected, setCollected]   = useState({});
  const [unsure, setUnsure]         = useState({}); // { [clientId]: error }, may have saved

  const normalizedSearch = search.trim().toLowerCase();

  // Everyone who still owes, collected from on this visit or not.
  const owing = useMemo(() => afterVisit(clients, collected)
    .filter(c => c.status !== 'INACTIVE' && balanceState(c.outstanding_balance).state === 'owes'),
  [clients, collected]);

  const dueClients = useMemo(() => owing
    .filter(c => normalizedSearch ? (c.name || '').toLowerCase().includes(normalizedSearch) : true)
    .sort((a, b) => Number(b.outstanding_balance) - Number(a.outstanding_balance)),
  [owing, normalizedSearch]);

  // Owed to you, from the balances on this screen.
  const owedTotal = useMemo(() => owing.reduce((s, c) => s + Number(c.outstanding_balance), 0), [owing]);

  // Skeletons for the first load only. usePeople is `loading` while it saves a
  // payment too; swapping the list out then closed the form, and a failed
  // payment came back as an empty form with no word of what went wrong.
  const firstLoad = loading && !(clients || []).length;

  const collectedEntries = useMemo(() => Object.values(collected), [collected]);
  const sessionTotal     = useMemo(() => collectedEntries.reduce((s, e) => s + e.amount, 0), [collectedEntries]);
  const sessionCount     = collectedEntries.length;

  // Closing the form on a payment that may have saved: read the balances again.
  const recheck = useCallback(() => {
    if (expandedId && unsure[expandedId]) refetch();
  }, [expandedId, unsure, refetch]);

  const handleExpand = useCallback(clientId => {
    recheck();
    setExpandedId(prev => prev === clientId ? null : clientId);
  }, [recheck]);

  const handleCancel = useCallback(() => { recheck(); setExpandedId(null); }, [recheck]);

  // "Check again": the balances are read, so the warning has done its work.
  const handleReread = useCallback(async () => {
    await refetch();
    setUnsure(({ [expandedId]: _done, ...rest }) => rest);
  }, [refetch, expandedId]);

  const handleRecord = useCallback(async ({ clientId, amount, method, notes }) => {
    const client = (clients || []).find(c => c.id === clientId);
    const result = await recordClientPayment(clientId, amount, today, notes, [], method);
    if (result?.success) {
      setCollected(prev => {
        const had = prev[clientId];
        const row = had && client && fromBefore(client, had)
          ? { updatedAt: had.updatedAt, balance: had.balance, since: r2(had.since + amount) }
          : { updatedAt: client?.updated_at, balance: Number(client?.outstanding_balance) || 0, since: amount };
        return {
          ...prev,
          [clientId]: { id: clientId, name: client?.name || 'Client', amount: r2((had?.amount || 0) + amount), ...row },
        };
      });
      setExpandedId(null);
    } else {
      const error = result?.cause || result?.error;
      if (error && classifyWrite(error).maySaved) setUnsure(prev => ({ ...prev, [clientId]: error }));
    }
    return result;
  }, [clients, recordClientPayment, today]);

  if (!canCollect) {
    return (
      <div className="flex min-h-[60vh] flex-col items-center justify-center text-center">
        <div className="mx-auto mb-3.5 grid h-12 w-12 place-items-center rounded-[14px] bg-tile text-body"><AlertCircle size={22} /></div>
        <h3 className="font-tight text-[17px] font-semibold">No access to collecting payments</h3>
        <p className="mt-1.5 text-[13.5px] text-body">You don't have permission to record payments.</p>
      </div>
    );
  }

  const dayWords = new Date(`${today}T00:00:00Z`).toLocaleDateString('en-IN', { weekday: 'long', day: 'numeric', month: 'short', timeZone: 'UTC' });

  return (
    <div className="flex flex-col pb-16">
      <div className="m-rise mb-4 flex flex-wrap items-center gap-3" style={{ '--i': 0 }}>
        <button type="button" onClick={() => navigate(-1)} className="m-press inline-flex items-center gap-1 font-tight text-[13px] font-semibold text-body hover:text-ink">
          <ChevronLeft size={15} /> Back
        </button>
        <span className="text-[13px] text-mute">{dayWords}</span>
        <div className="flex-1" />
        <BalanceFigure amount={owedTotal} cur={currencySymbol} size="strip" className="mr-2" />
        <span className={cn('rounded-pill px-3 py-1.5 text-[12.5px]', sessionCount > 0 ? 'bg-good-soft text-good-text' : 'bg-well text-body')}>
          <b className="font-tight font-semibold tabular-nums">{money(sessionTotal, currencySymbol)}</b> from {sessionCount} {sessionCount === 1 ? 'client' : 'clients'} on this visit
        </span>
      </div>

      <div className="mx-auto w-full max-w-[760px]">
        <label className="m-rise relative block" style={{ '--i': 1 }}>
          <Search size={15} className="pointer-events-none absolute left-3 top-1/2 -translate-y-1/2 text-mute" />
          <Input value={search} onChange={e => setSearch(e.target.value)} placeholder="Search clients by name" className="h-10 pl-9 pr-9" aria-label="Search clients" />
          {search && (
            <button type="button" onClick={() => setSearch('')} aria-label="Clear search"
              className="absolute right-2.5 top-1/2 grid h-6 w-6 -translate-y-1/2 place-items-center rounded-xl text-mute hover:bg-well">
              <X size={14} />
            </button>
          )}
        </label>

        <div className="mt-5"><RefreshFailedStrip f={freshness} what="the latest balances" /></div>
        <Eyebrow className="m-rise mb-2 mt-5 flex items-center gap-2">Outstanding{!firstLoad && ` · ${dueClients.length}`} <SavedTag f={freshness} /></Eyebrow>
        {firstLoad ? (
          <div className="grid gap-2">{[0, 1, 2].map(i => <Skeleton key={i} className="h-[58px] w-full rounded-[14px]" />)}</div>
        ) : dueClients.length === 0 ? (
          <div className="rounded-2xl border border-dashed border-[#D9DADC] bg-surface px-6 py-12 text-center">
            {normalizedSearch ? (
              <>
                <h3 className="font-tight text-[16px] font-semibold">No clients match your search</h3>
                <p className="mt-1 text-[13px] text-body">Try a different name.</p>
              </>
            ) : (
              <>
                <div className="mx-auto mb-3 grid h-12 w-12 place-items-center rounded-[14px] bg-good-soft text-good-text"><CheckCircle2 size={22} /></div>
                <h3 className="font-tight text-[16px] font-semibold">All caught up</h3>
                <p className="mt-1 text-[13px] text-body">{sessionCount > 0 ? 'Every outstanding balance has been collected.' : 'No outstanding balances.'}</p>
              </>
            )}
          </div>
        ) : (
          <div className="grid gap-2">
            {dueClients.map(client =>
              expandedId === client.id ? (
                <CollectForm key={client.id} client={client} currencySymbol={currencySymbol} hold={moneyHold} fresh={freshness}
                  unsure={unsure[client.id]} onCancel={handleCancel} onSubmit={handleRecord} onReread={handleReread} />
              ) : (
                <DueRow key={client.id} client={client} currencySymbol={currencySymbol} onExpand={handleExpand} collected={collected[client.id]?.amount} />
              )
            )}
          </div>
        )}

        {collectedEntries.length > 0 && (
          <>
            <Eyebrow className="mb-2 mt-6 text-good-text">Collected on this visit · {collectedEntries.length}</Eyebrow>
            <div className="grid gap-2">
              {collectedEntries.map(entry => (
                <div key={entry.id} className="flex items-center gap-3 rounded-[14px] bg-good-soft px-4 py-3 text-good-text">
                  <CheckCircle2 size={20} className="shrink-0" />
                  <b className="min-w-0 flex-1 truncate font-tight text-[14px] font-semibold">{entry.name}</b>
                  <span className="font-tight text-[14px] font-semibold tabular-nums">{money(entry.amount, currencySymbol)} collected</span>
                </div>
              ))}
            </div>
          </>
        )}
      </div>
    </div>
  );
}
