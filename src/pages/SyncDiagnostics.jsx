/**
 * SyncDiagnostics: desktop, and web shops with local-first saving on.
 *
 * What is still in this computer's queue and why: a bill with its own payments and changes, everything else alone. What
 * the server refused can be sent again, or (a bill, a customer's payment, a new expense or product) discarded once the server says that it does
 * not have it (lib/discardRefused). The queue can be exported for support.
 */
import React, { useEffect, useState, useCallback, useRef } from 'react';
import { useNavigate } from 'react-router-dom';
import { RefreshCw, Download, ArrowLeft, AlertTriangle, CheckCircle2, Loader2, Plus, WifiOff } from 'lucide-react';
import { readAllOpsStrict, getActiveOwner, opBelongsTo, summariseOps } from '../lib/offline/outbox.js';
import { syncNow } from '../lib/offline/syncEngine.js';
import { getRecords } from '../lib/offline/cache.js';
import { localFirstEnabled } from '../lib/offline/mode.js';
import { aboutOp } from '../lib/refusedPayments';
import { discardRefused, isRefused, kindOf, queueCards, SENDING_NOW } from '../lib/discardRefused';
import { discardNotes } from '../lib/discardNotes';
import { askServerHas } from '../lib/askServerHas';
import { retryOne } from '../lib/retryOne';
import { errorCodeInfo } from '../lib/errorCodes';
import { supabase } from '../lib/supabase';
import { cn, formatCurrency, formatShortDateTime, refTail } from '../lib/utils';
import { useAuth } from '../context/AuthContext';
import { useTenant } from '../context/TenantContext';
import useOnline from '../hooks/useOnline';
import { Button } from '../components/ui/button';
import QueueCard from '../components/sync/QueueCard';
import DiscardDialog from '../components/sync/DiscardDialog';
import { sentence, sendsWords, stateWords, titleOf, withIt } from '../components/sync/queueWords';

const isElectron = () => {
  if (typeof navigator === 'undefined') return false;
  return /Electron/i.test(navigator.userAgent) || !!window?.electron;
};

const NOTICE = { amber: 'bg-amber-soft', good: 'bg-good-soft', grey: 'bg-well' };
const Notice = ({ tone, icon: Icon, iconClass, children }) => (
  <div role="status" className={cn('mb-4 flex gap-3 rounded-[10px] px-4 py-3 text-[14px] leading-[1.45] text-ink', NOTICE[tone])}>
    <Icon size={17} className={cn('mt-0.5 shrink-0', iconClass)} aria-hidden="true" />
    <div className="min-w-0 break-words">{children}</div>
  </div>
);

const NOTE_OF = { expense: 'Expense', product: 'Product', change: 'A change' };
const Discarded = ({ notes, cash }) => (
  <section className="mt-8">
    <h2 className="font-tight text-[15px] font-semibold text-ink">Discarded on this computer</h2>
    <p className="mt-0.5 text-[13px] text-body">A note only. These are never sent.</p>
    {notes.map((n) => (
      <div key={`${n.id} ${n.at}`} className="mt-2 flex justify-between gap-3 rounded-[14px] bg-tile px-4 py-3.5">
        <div className="min-w-0 break-words text-[13px] text-body">
          <b className="block font-tight text-[14px] font-semibold text-ink-2">{n.what === 'bill' ? `Bill ${n.number || refTail(n.id)}` : NOTE_OF[n.what] ? [NOTE_OF[n.what], n.name].filter(Boolean).join(' ') : n.number ? `Payment on bill ${n.number}` : 'Payment'}</b>
          <div>{[n.customer, `discarded${n.by ? ` by ${n.by}` : ''}, ${formatShortDateTime(n.at)}`].filter(Boolean).join(' · ')}</div>
          {n.code && <div>Was refused: {errorCodeInfo(n.code).title.toLowerCase()}</div>}
        </div>
        <b className="shrink-0 font-tight text-[14px] font-semibold tabular-nums text-ink-2">{n.amount > 0 && cash(n.amount)}</b>
      </div>
    ))}
  </section>
);

const SyncDiagnostics = () => {
  const navigate = useNavigate();
  const online = useOnline();
  const { currentUser } = useAuth() || {};
  const { businessProfile } = useTenant() || {};
  const cash = (n) => formatCurrency(n, businessProfile?.currencySymbol || '₹');
  const [jobs, setJobs] = useState(null);        // null: not read yet
  const [unread, setUnread] = useState(null);    // why the queue could not be read
  const [busy, setBusy] = useState(false);
  const [status, setStatus] = useState(null);
  const [sending, setSending] = useState(null);  // opId
  const [asking, setAsking] = useState(null);    // { card, about, busy, result }
  const [discarded, setDiscarded] = useState(null);

  // Whether the browser has promised not to evict this computer's storage
  // (navigator.storage.persist(), asked once at startup in OfflineContext).
  // null = cannot tell on this runtime.
  const [persisted, setPersisted] = useState(null);
  useEffect(() => {
    let off = false;
    (async () => {
      try {
        const v = await navigator.storage?.persisted?.();
        if (!off) setPersisted(typeof v === 'boolean' ? v : null);
      } catch (err) {
        console.warn('[SyncDiagnostics] storage.persisted() failed:', err);
      }
    })();
    return () => { off = true; };
  }, []);

  // This device's copy, to say which invoice and customer a job is about.
  const [known, setKnown] = useState({});
  const here = useRef(true);
  const refresh = useCallback(async () => {
    try {
      const all = await readAllOpsStrict();
      const [invoices, sales, clients] = all.length ? await Promise.all(['invoices', 'sales', 'clients'].map(getRecords)) : [];
      if (!here.current) return;
      if (all.length) setKnown({ invoices, sales, clients });
      setJobs(all); setUnread(null);
    } catch (err) {
      console.error('[SyncDiagnostics] the queue could not be read:', err);
      if (here.current) setUnread(err?.message || String(err));
    }
  }, []);

  // The queue tells every tab when an entry is added, tried or removed.
  useEffect(() => {
    here.current = true;
    refresh();
    let channel = null;
    try {
      channel = new BroadcastChannel('stockmate-outbox');
      channel.onmessage = () => refresh();
    } catch (err) { console.warn('[SyncDiagnostics] other tabs are not heard:', err); }
    return () => { here.current = false; channel?.close(); };
  }, [refresh]);

  // A web shop with local-first saving on has an outbox too, and this page is
  // the one place that shows why the server refused a waiting bill.
  if (!(isElectron() || localFirstEnabled())) {
    return (
      <div className="p-10">
        <p className="text-sm text-ink-secondary">Sync Diagnostics is for the desktop app and shops that save bills on the device.</p>
      </div>
    );
  }

  // Ops kept for another shop (or one that cannot be told) are never sent
  // under this login: counted on their own, with nothing to press.
  const owner = getActiveOwner();
  const all = jobs || [];
  const counts = summariseOps(all, owner);
  const mine = all.filter((j) => opBelongsTo(j, owner));
  const others = all.filter((j) => !opBelongsTo(j, owner));
  const cards = queueCards(all, owner);
  const notes = discardNotes(owner);
  const off = !online || busy || !!sending;

  const sendRest = () => { syncNow().catch((err) => console.error('[SyncDiagnostics] the rest was not sent:', err)).finally(refresh); };

  const onRetryAll = async () => {
    setBusy(true); setStatus(null); setDiscarded(null);
    try {
      // Every entry is sent, refused ones too. They keep their state: one that
      // is refused again stays refused, and can still be discarded.
      const ts = await syncNow();
      // The sync leaves out a change whose bill the server did not have: sent here, alone.
      for (const { op } of ts ? queueCards(await readAllOpsStrict(), getActiveOwner()) : []) {
        if (op.status === 'FAILED' && op.table === 'sales' && op.type === 'update') await retryOne(op.opId, { client: supabase });
      }
      const left = (await readAllOpsStrict()).filter((o) => opBelongsTo(o, getActiveOwner())).length;
      setStatus(!ts ? `Not sent: ${SENDING_NOW}.` : left ? `Tried again. ${left} ${left === 1 ? 'is' : 'are'} still here.` : 'Tried again. Everything was sent.');
    } catch (err) {
      console.error('[SyncDiagnostics] retry all:', err);
      setStatus(`Could not try again: ${err.message || err}`);
    } finally {
      await refresh();
      setBusy(false);
    }
  };

  const onExport = () => {
    const payload = {
      exported_at: new Date().toISOString(),
      count: all.length,
      jobs: all,
    };
    const blob = new Blob([JSON.stringify(payload, null, 2)], { type: 'application/json' });
    const url = URL.createObjectURL(blob);
    const a = document.createElement('a');
    a.href = url;
    a.download = `sync_queue_${Date.now()}.json`;
    document.body.appendChild(a);
    a.click();
    document.body.removeChild(a);
    URL.revokeObjectURL(url);
    setStatus(`Exported ${all.length} ${all.length === 1 ? 'entry' : 'entries'}.`);
  };

  const onRetry = async ({ op }) => {
    setSending(op.opId); setStatus(null); setDiscarded(null);
    const name = titleOf(op, aboutOp(op, known));
    const res = await retryOne(op.opId, { client: supabase });
    setStatus(res.sent ? `${name} was sent.` : `${name} was not sent: ${sentence(res.why)}`);
    await refresh();
    setSending(null);
    if (res.sent) sendRest();
  };

  const onDiscard = async () => {
    const { card, about } = asking;
    setAsking({ ...asking, busy: true }); setStatus(null); setDiscarded(null);
    const res = await discardRefused(card.op.opId, {
      tenantId: owner, by: currentUser?.name || currentUser?.email || null, about, client: supabase,
      ask: (kind, id) => askServerHas(supabase, owner, kind, id),
    });
    await refresh();
    if (res.kind === 'discarded') {
      setDiscarded({ ...res, title: titleOf(card.op, about), kind: card.kind });
      setAsking(null);
    } else setAsking({ card, about, busy: false, result: res });
    if (res.kind === 'saved') sendRest();
  };

  const went = discarded && withIt(discarded.payments, discarded.changes, cash, 'Its ');
  return (
    <div className="mx-auto max-w-5xl p-5 md:p-10">
      <button type="button" onClick={() => navigate(-1)} className="mb-6 flex items-center gap-2 text-[14px] text-body hover:text-ink">
        <ArrowLeft size={16} /> Back
      </button>

      <div className="mb-5 flex flex-col gap-3 sm:flex-row sm:items-start sm:justify-between">
        <div>
          <h1 className="font-tight text-[24px] font-semibold tracking-[-0.01em] text-ink">Sync Diagnostics</h1>
          {cards.length > 0 && <p className="mt-1 text-[14px] text-body">{stateWords(cards)}</p>}
        </div>
        <div className="sm:text-right">
          <div className="flex flex-wrap gap-2 sm:justify-end">
            <Button variant="secondary" onClick={refresh} disabled={busy}>Refresh</Button>
            <Button variant="secondary" onClick={onExport} disabled={!all.length}><Download /> Export</Button>
            <Button variant="dark" onClick={onRetryAll} disabled={off || !mine.length}>
              {busy ? <Loader2 className="animate-spin" /> : <RefreshCw />} Retry all{mine.length > 0 && ` (${mine.length})`}
            </Button>
          </div>
          {mine.length > 0 && <p className="mt-2 text-[13px] text-body">{sendsWords(mine)}</p>}
        </div>
      </div>

      {!online ? (
        <Notice tone="grey" icon={WifiOff}>
          <b className="font-semibold">No internet. Discard and Retry are off.</b> Before a bill is discarded, the server must say it does not have it. They come back when the internet does.
        </Notice>
      ) : discarded ? (
        <Notice tone="good" icon={CheckCircle2} iconClass="text-good-text">
          <b className="font-semibold">{discarded.title} discarded.</b>{' '}
          {went && `${went} went with it. `}
          {!discarded.whole && 'Some of what waits behind it could not be taken out and is still in the list. '}
          {!discarded.noted && 'This computer could not keep a note of it. '}
          {discarded.kind !== 'change' && `If the ${discarded.kind === 'bill' ? 'sale' : discarded.kind} was real, enter it again.`}
          {discarded.kind === 'bill' && <div className="mt-2"><Button size="sm" className="bg-surface text-ink-2 hover:bg-tile" onClick={() => navigate('/sales')}><Plus /> New sale</Button></div>}
        </Notice>
      ) : cards.some((c) => c.kind === 'bill' && isRefused(c.op)) && (
        <Notice tone="amber" icon={AlertTriangle} iconClass="text-amber-text">
          <b className="font-semibold">Entered a refused bill again?</b> Discard the old one here. If not, it can still be sent and the sale is saved twice.
        </Notice>
      )}

      {counts.otherShop > 0 && (
        <Notice tone="amber" icon={AlertTriangle} iconClass="text-amber-text">
          Kept for another shop: <b className="font-semibold">{counts.otherShop}</b>
          {counts.otherShopBills > 0 && <> ({counts.otherShopBills} bill{counts.otherShopBills === 1 ? '' : 's'})</>}.
          {' '}{counts.otherShop === 1 ? 'It is' : 'They are'} not sent under this shop's sign-in and will be sent when that shop signs in again.
          {' '}This shop's own: <b className="font-semibold">{counts.mine}</b>.
        </Notice>
      )}

      {status && <p role="status" className="mb-4 break-words rounded-[10px] bg-tile px-4 py-3 text-[14px] text-ink">{status}</p>}

      {unread && <p role="alert" className="mb-4 rounded-[10px] bg-bad-soft px-4 py-3 text-[14px] text-bad-text">This computer's queue could not be read: {sentence(unread)} Press Refresh.</p>}
      {!unread && jobs && !all.length && (
        <div className="rounded-[14px] border border-line bg-surface p-12 text-center">
          <CheckCircle2 size={40} className="mx-auto mb-3 text-good" aria-hidden="true" />
          <p className="text-[15px] font-semibold text-ink">Nothing is waiting</p>
          <p className="mt-1 text-[13px] text-body">Everything made on this computer has reached the server.</p>
        </div>
      )}
      {cards.map((card) => (
        <QueueCard key={card.op.opId} card={card} about={aboutOp(card.op, known)} cash={cash} off={off} sending={sending === card.op.opId}
          onRetry={onRetry} onDiscard={(c) => setAsking({ card: c, about: aboutOp(c.op, known), busy: false, result: null })} />
      ))}
      {others.map((op) => (
        <QueueCard key={op.opId} otherShop card={{ op, kind: kindOf(op), payments: [], changes: [], shared: [] }} about={aboutOp(op, {})} cash={cash} off />
      ))}

      {notes.length > 0 && <Discarded notes={notes} cash={cash} />}

      <p className="mt-6 text-[12.5px] text-body">
        Storage on this computer:{' '}
        {persisted === true
          ? 'kept (persistent). The browser will not clear it to free space.'
          : persisted === false
            ? <b className="font-semibold text-bad-text">not persistent. The browser may clear it when the disk is low, including bills not sent yet.</b>
            : 'unknown on this computer.'}
      </p>

      {asking && (
        <DiscardDialog {...asking} cash={cash} online={online} onKeep={() => setAsking(null)} onDiscard={onDiscard}
          onOpenBill={() => navigate('/sales', { state: { openSaleId: String(asking.card.op.payload.p_id) } })} />
      )}
    </div>
  );
};

export default SyncDiagnostics;
