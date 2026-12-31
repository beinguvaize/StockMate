import React, { useState, useMemo, useEffect, useCallback, useRef } from 'react';
import { buildClientStatement, unpaidBills, runningTotalOfShown, METHOD_LABEL } from '../lib/clientStatement';
import { readSaleReceipts } from '../lib/saleReceipts';
import { shadowCustomerStatement } from '../lib/rustcore/statementShadow';
import { useParams, useNavigate, useLocation } from 'react-router-dom';
import { useAuth } from '../context/AuthContext';
import { useTenant } from '../context/TenantContext';
import { useNotifications } from '../context/NotificationContext';
import { usePeople } from '../hooks/usePeople';
import { useSales } from '../hooks/useSales';
import { supabase } from '../lib/supabase';
import { PageSkeleton } from '../components/ui/States';
import { ChevronLeft, ChevronRight, Search, Pencil, MessageCircle, FileText, AlertCircle, MoreHorizontal, Trash2, ArrowUpRight } from 'lucide-react';
import { RowMenu, MenuItem } from '../components/ui/RowMenu';
import DeleteBillDialog from '../components/sales/DeleteBillDialog';
import DeleteClientDialog from '../components/clients/DeleteClientDialog';
import { billTargetFor, billBlocks, billRef } from '../lib/billDelete';
import { todayISOInAppTZ, formatDate, cn } from '../lib/utils';
import { dateBounds, dateProblem } from '../lib/billDate';
import { classifyWrite } from '../lib/serverReach';
import {
  money, clientFacts, clientSummary, daysSince, ageWords, creditWords, rangeStartFor, ledgerWindow,
} from '../lib/clientView';
import { Button } from '../components/ui/button';
import { Input } from '../components/ui/input';
import { Seg } from '../components/documents/DocParts';
import PaymentFailure from '../components/clients/PaymentFailure';
import { checkedText, repeatText } from '../lib/clientPaymentCheck';
import { Pill, Eyebrow } from '../components/payroll/parts';
import { SummaryStrip } from '../components/clients/parts';
import { METHODS } from '../components/clients/CollectPaymentDialog';
import ClientForm from '../components/clients/ClientForm';
import ReminderDialog from '../components/clients/ReminderDialog';
import EditPaymentDialog from '../components/clients/EditPaymentDialog';
import DeletePaymentDialog from '../components/clients/DeletePaymentDialog';
import { PaymentActionsCell, STICKY_ACTIONS } from '../components/clients/PaymentRowMenu';
import { HeldButton, RefreshBar, RefreshFailedStrip, SavedTag } from '../components/UpdatingState';
import { holdGate, NO_FRESHNESS } from '../lib/moneyGate';
import { savedTime } from '../lib/updatingView';
import { paymentTargetFor, knownBalance, readClientReceipts, queuedPaymentDeletes, leftTheQueue } from '../components/clients/paymentActions';
import { isElectron } from '../lib/offline/hookAdapter';
import { allOps } from '../lib/offline/outbox';
import { onSyncCycle } from '../lib/offline/syncEngine';
import StatementViewer, { RANGES } from '../components/clients/StatementViewer';
import PayBackCreditDialog from '../components/refunds/PayBackCreditDialog';
import DeleteRefundDialog from '../components/refunds/DeleteRefundDialog';
import RefundSlip from '../components/refunds/RefundSlip';
import { RefundRowMenu, RefundDoneToast, shareRefundSlip } from '../components/refunds/RefundParts';
import {
  readClientRefunds, readCanRefund, readRefundLimit, refundClientCredit, deleteClientRefund,
} from '../lib/clientRefundApi';
import { refundToastText } from '../lib/clientRefund';
import useOnline from '../hooks/useOnline';
import { useLateFailure } from '../hooks/useLateFailure';

/**
 * Client Account (web redesign, approved mockups clients-10, 11, 12, 18):
 * the statement on the left, what is owed and "Record a payment" on the
 * right, the client summary on top.
 *
 * Every read and write is today's. The statement is lib/clientStatement's;
 * recording a payment is usePeople.recordClientPayment with no invoice ids
 * (settle_client_payment, oldest bill first); editing and deleting a receipt
 * are edit_client_payment and delete_client_payment. Same rule as before: any
 * amount above zero, Cash · Bank · UPI · Cheque, the date as chosen.
 */
const ClientSettlement = () => {
  const { id } = useParams();
  const navigate = useNavigate();
  const location = useLocation();
  const { hasPermission, currentUser, isOwner } = useAuth();
  const { currentTenantId, businessProfile } = useTenant();
  const { addNotification } = useNotifications();
  const { clients, recordClientPayment, unsurePayment, checkClientPayment, deleteClientPayment, editClientPayment, updateClient, addClient, deleteClient, refetch, loading: peoLoading, freshness: peopleFresh = NO_FRESHNESS, paymentFreshness: peoplePayFresh = NO_FRESHNESS } = usePeople(currentTenantId);
  const { invoices, sales, salesReturns, deleteSale, loading: salesLoading, refetch: refetchSales, freshness: salesFresh = NO_FRESHNESS, paymentFreshness: salesPayFresh = NO_FRESHNESS } = useSales(currentTenantId);
  // The balance and the bills on screen: while either is a saved copy,
  // recording, editing and deleting payments wait (lib/moneyGate). Only the
  // lists a payment starts from (clients, sales, invoices) hold them: a failed
  // re-check of staff, users or returns no longer greys the ⋮ menu.
  const hold = holdGate(peoplePayFresh, salesPayFresh);
  const freshView = peopleFresh?.savedCopy || peopleFresh?.error ? peopleFresh : salesFresh;
  const cur = businessProfile?.currencySymbol || '₹';
  const today = todayISOInAppTZ();

  const loading = peoLoading || salesLoading;

  const client = useMemo(() =>
    (clients || []).find(c => String(c.id) === String(id)),
    [clients, id]
  );

  const [paymentData, setPaymentData] = useState({
    amount: '',
    date: todayISOInAppTZ(),
    notes: '',
    paymentMethod: 'CASH'
  });
  const [paymentError, setPaymentError] = useState('');
  const [failedPayment, setPaymentFailure] = useState(null);
  const [isSubmitting, setIsSubmitting] = useState(false);
  // One that may have saved is remembered when the page is left and opened
  // again. This page's own payment on its way is not in doubt.
  const paymentFailure = failedPayment || (!isSubmitting && unsurePayment?.(id)) || null;
  const [checkedNote, setCheckedNote] = useState(''); // what "Check again" found
  const [confirming, setConfirming] = useState(false);
  const [searchTerm, setSearchTerm] = useState('');
  const inFlight = useRef(false);
  const { here, said } = useLateFailure(addNotification, () => refetch?.());   // here: false once this client's page is left
  // The answer came after the page was left: said as a notice, with the client's name.
  const lateFailure = (cause, amount, { what = 'Payment', way = 'from', noun = 'payment', first = 'open their account and press "Check again" before recording it again' } = {}) => {
    if (here.current) return;
    const f = classifyWrite(cause, { noun });
    addNotification(`${what} of ${money(amount, cur, { paise: 'always' })} ${way} ${client.name}: ${f.title}. ${f.maySaved
      ? `It may have been saved: ${first}. (${f.detail})` : f.detail}`, 'error', 0);
  };
  // The page would have shown it; after leaving, a notice does.
  const lateDone = (words) => { if (!here.current) addNotification(words, 'success'); };
  const [success, setSuccess] = useState(false);
  const [paymentHistory, setPaymentHistory] = useState([]);
  // Receipts read state: until they land (or when they cannot be read) the
  // statement says so instead of drawing bills with receipts missing.
  const [historyLoaded, setHistoryLoaded] = useState(false);
  const [historyError, setHistoryError] = useState(null);
  // Desktop: receipt deletes waiting in the sync queue (by payment id), and
  // the ones the server refused, with its reason.
  const [queuedDeletes, setQueuedDeletes] = useState(() => ({ pending: new Map(), refused: new Map() }));
  const watchedDeletes = useRef(new Set());
  const seenRefused = useRef(new Set());
  // Sale ledger rows for this client's sales — one per payment event, each with
  // the date the money actually arrived. Without them the statement credits a
  // sale's whole paidAmount on the BILL's date, so a 1,185 collected on 31 Aug
  // against a 10 Aug bill shows up on the 10th.
  const [saleReceipts, setSaleReceipts] = useState([]);
  const [expandedRow, setExpandedRow] = useState(null); // ledger row showing its products
  // Opens on this month. Older entries are not lost — the brought-forward
  // row carries their balance in, so the running figures stay true.
  const [range, setRange] = useState('1M');             // 1M | 3M | FY | ALL
  const [rowKind, setRowKind] = useState('ALL');        // ALL | SALE | PAYMENT
  const [newestFirst, setNewestFirst] = useState(false);
  const [editing, setEditing] = useState(false);
  const [reminding, setReminding] = useState(false);
  const [viewing, setViewing] = useState(false);
  const [editTarget, setEditTarget] = useState(null);
  const [deleteTarget, setDeleteTarget] = useState(null);
  const [deleteBill, setDeleteBill] = useState(null);       // sale being deleted (W3)
  const [deletingClient, setDeletingClient] = useState(false); // More -> Delete client (W5/W6)
  const amountRef = useRef(null);
  // Cash return and refund (mockup Web 2-4): this client's refunds, who may
  // pay back, and the dialogs.
  const [refunds, setRefunds] = useState([]);
  const [refundsLoaded, setRefundsLoaded] = useState(false);
  const [refundsError, setRefundsError] = useState(null);
  const [canRefund, setCanRefund] = useState(null);
  const [payingBack, setPayingBack] = useState(false);
  const [deletingRefund, setDeletingRefund] = useState(null);
  const [slipRefund, setSlipRefund] = useState(null);
  const [refundToast, setRefundToast] = useState(null);
  const online = useOnline();

  // Every receipt for this client (paged, not the newest 50) + collector
  // names. Returns the rows, or null when they could not be read.
  const loadHistory = useCallback(async () => {
    if (!id || !currentTenantId) return null;
    const { rows, error } = await readClientReceipts(supabase, { tenantId: currentTenantId, clientId: id });
    if (error) {
      // Never an incomplete statement that looks complete: the statement
      // waits for a read that has every receipt.
      console.error('client_payments fetch error:', error);
      setHistoryError(error);
      setHistoryLoaded(false);
      return null;
    }
    setPaymentHistory(rows);
    setHistoryLoaded(true);
    setHistoryError(null);
    return rows;
  }, [id, currentTenantId]);
  useEffect(() => { setHistoryLoaded(false); setHistoryError(null); setPaymentHistory([]); }, [id, currentTenantId]);
  useEffect(() => { loadHistory(); }, [loadHistory, success]); // refetch after successful payment

  // Live refunds of this client. Until they are read (or when they cannot
  // be) the statement waits, as it does for receipts: a balance drawn
  // without them would be wrong.
  const loadRefunds = useCallback(async () => {
    if (!id || !currentTenantId) return null;
    const { rows, error } = await readClientRefunds(supabase, { tenantId: currentTenantId, clientId: id });
    if (error) {
      console.error('client_refunds fetch error:', error);
      setRefundsError(error);
      setRefundsLoaded(false);
      return null;
    }
    setRefunds(rows);
    setRefundsLoaded(true);
    setRefundsError(null);
    return rows;
  }, [id, currentTenantId]);
  useEffect(() => { setRefundsLoaded(false); setRefundsError(null); setRefunds([]); }, [id, currentTenantId]);
  useEffect(() => { loadRefunds(); }, [loadRefunds]);
  useEffect(() => {
    let alive = true;
    if (!currentUser?.id) return undefined;
    readCanRefund(currentUser.id).then((v) => { if (alive) setCanRefund(v); });
    return () => { alive = false; };
  }, [currentUser?.id]);
  // From a refused Undo / Void (Web 5): "Delete the refund first" opens
  // Web 4 here for that refund, for the owner.
  const askedDelete = location.state?.deleteRefundId || null;
  const openedAsked = useRef(null);
  useEffect(() => {
    if (!askedDelete || !refundsLoaded || openedAsked.current === askedDelete || !isOwner) return;
    const r = refunds.find((x) => x.id === askedDelete);
    openedAsked.current = askedDelete;
    if (r) setDeletingRefund(r);
  }, [askedDelete, refundsLoaded, refunds, isOwner]);

  // Desktop: read the outbox for this shop's queued receipt deletes. A delete
  // that left the queue was sent: re-read the receipts and the balance, and
  // say "deleted" only when the server no longer has the receipt.
  // Through refs: the hooks' functions need not be stable for this to run
  // only on mount, after a queued delete and after each sync cycle.
  const reread = useRef({});
  reread.current = { refetch, refetchSales, addNotification };
  const checkQueue = useCallback(async () => {
    if (!isElectron() || !currentTenantId) return;
    let ops;
    try { ops = await allOps(); } catch (err) { console.error('[clients] could not read the sync queue:', err); return; }
    const q = queuedPaymentDeletes(ops, currentTenantId);
    const gone = leftTheQueue(watchedDeletes.current, q);
    const newlyRefused = [...q.refused.keys()].filter(pid => !seenRefused.current.has(pid));
    watchedDeletes.current = new Set([...q.pending.keys(), ...q.refused.keys()]);
    seenRefused.current = new Set(q.refused.keys());
    setQueuedDeletes(q);
    // A delete sent, or newly refused (its row comes back): read the
    // receipts and the balance again from the server.
    if (gone.length === 0 && newlyRefused.length === 0) return;
    const rows = await loadHistory();
    reread.current.refetch?.();
    reread.current.refetchSales?.();
    if (rows) {
      const still = new Set(rows.map(r => r.id));
      const deleted = gone.filter(pid => !still.has(pid));
      if (deleted.length) reread.current.addNotification(deleted.length === 1 ? 'Payment deleted. The balance was worked out again.' : `${deleted.length} payments deleted. The balance was worked out again.`, 'success');
    }
  }, [currentTenantId, loadHistory]);
  useEffect(() => {
    if (!isElectron()) return undefined;
    checkQueue();
    return onSyncCycle(() => { checkQueue(); });
  }, [checkQueue]);

  // Ledger rows for this client's sales. Fetched by the sale ids already in
  // scope rather than by client, because account_transactions has no client
  // column — it references the sale. Kept separate from the payment-history
  // effect so a failure here degrades to the old single-credit behaviour
  // (buildClientStatement falls back) instead of emptying the statement.
  useEffect(() => {
    if (!id || !currentTenantId) { setSaleReceipts([]); return; }
    const saleIds = (sales || [])
      .filter(s => String(s.shopId ?? s.clientId ?? '') === String(id))
      .map(s => s.id)
      .filter(Boolean);
    if (!saleIds.length) { setSaleReceipts([]); return; }
    let alive = true;
    readSaleReceipts(supabase, currentTenantId, saleIds).then((data) => {
      if (alive) setSaleReceipts(data);
    }).catch((error) => {
      if (!alive) return;
      console.error('sale receipts fetch error:', error);
      setSaleReceipts([]);
    });
    return () => { alive = false; };
  }, [id, currentTenantId, sales, success]);

  // Full statement ledger (src/lib/clientStatement.js). includeSettled: a paid
  // bill enters as a debit AND its payment, so the closing balance is unchanged.
  const statementRows = useMemo(
    () => buildClientStatement({ client, sales, invoices, paymentHistory, saleReceipts, salesReturns, refunds, includeSettled: true }),
    [client, sales, invoices, paymentHistory, saleReceipts, salesReturns, refunds]);

  // ── Period window, as before: a window plus a brought-forward row ──
  const rangeStart = useMemo(() => rangeStartFor(range, today), [range, today]);
  const win = useMemo(() => ledgerWindow(statementRows, rangeStart), [statementRows, rangeStart]);
  // The Rust core's second opinion (lib/rustcore/statementShadow): shows and changes nothing.
  const statementRead = !!client && !loading && historyLoaded && refundsLoaded;
  useEffect(() => {
    if (statementRead) shadowCustomerStatement(currentTenantId, { client, sales, invoices, paymentHistory, saleReceipts, salesReturns, refunds }, rangeStart, statementRows, win);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [statementRead, win]);
  const ledgerInRange = win.inRange;
  const ledgerHiddenBefore = win.hiddenBefore;
  const ledgerOpening = win.opening;

  const ledgerFiltered = useMemo(() => {
    const q = searchTerm.trim().toLowerCase();
    return ledgerInRange.filter(r => {
      // Payments shows payments and refunds together (mockup Web 3).
      const money_ = r.type === 'PAYMENT' || r.type === 'REFUND';
      if (rowKind === 'SALE'    && money_) return false;
      if (rowKind === 'PAYMENT' && !money_) return false;
      if (!q) return true;
      return `${r.description} ${r.id}`.toLowerCase().includes(q);
    });
  }, [ledgerInRange, rowKind, searchTerm]);

  const ledgerRowsView = useMemo(
    () => (newestFirst ? [...ledgerFiltered].reverse() : ledgerFiltered),
    [ledgerFiltered, newestFirst]);

  // On a filtered view the last column is a running total of the rows shown,
  // not a balance (see runningTotalOfShown).
  const { byId: runningShown, total: shownTotal } = useMemo(
    () => runningTotalOfShown(ledgerFiltered, rowKind),
    [ledgerFiltered, rowKind]);

  // Closing is always across all history.
  const ledgerClosing = win.closing;
  const ledgerTotals = { debit: win.debit, credit: win.credit, paidBack: win.paidBack || 0 };

  // Bills not fully paid, as today's "Unpaid" count.
  const clientInvoices = useMemo(() => unpaidBills({ client, sales, invoices }), [client, invoices, sales]);

  const facts = useMemo(() => (client ? clientFacts([client], sales, paymentHistory)[client.id] : null), [client, sales, paymentHistory]);
  const summary = useMemo(() => (client ? clientSummary(sales, client.id, today) : null), [sales, client, today]);

  const canEdit = hasPermission('clients', 'edit') !== false;
  // Bills are changed with the Sales page's own right (delete_sale checks it
  // too); deleting the client with the Clients list's.
  const canEditSales = hasPermission('sales', 'edit') !== false;
  const canDeleteClient = !!hasPermission('clients', 'delete');
  const returnedSaleIds = useMemo(
    () => new Set((salesReturns || []).filter(r => !r.deleted_at).map(r => r.sale_id).filter(Boolean)),
    [salesReturns]);

  // Back from editing a bill on Sales: the bill's row comes into view.
  const focusRow = location.state?.focusRow || null;
  useEffect(() => {
    if (!focusRow || loading || !historyLoaded) return;
    const key = String(focusRow).replace(/["\\]/g, '');
    const el = document.querySelector(`[data-row-id="${key}"]`);
    el?.scrollIntoView?.({ block: 'center' });
  }, [focusRow, loading, historyLoaded]);

  const startSubmit = (e) => {
    e?.preventDefault();
    if (!client) return;
    // The last payment may have saved: no second one until it is checked.
    if (paymentFailure && classifyWrite(paymentFailure).maySaved) return;
    setPaymentError('');
    setPaymentFailure(null);
    setCheckedNote('');
    const amt = parseFloat(paymentData.amount);
    if (isNaN(amt) || amt <= 0) { setPaymentError('Enter a valid payment amount.'); return; }
    const badDate = dateProblem(paymentData.date, { what: 'payment' });
    if (badDate) { setPaymentError(badDate); return; }
    // Explicit confirmation before money is recorded (was window.confirm).
    setConfirming(true);
  };

  const handleSubmit = async () => {
    if (!client || inFlight.current) return;
    const amt = parseFloat(paymentData.amount);
    if (isNaN(amt) || amt <= 0) { setPaymentError('Enter a valid payment amount.'); setConfirming(false); return; }
    const badDate = dateProblem(paymentData.date, { what: 'payment' });
    if (badDate) { setPaymentError(badDate); setConfirming(false); return; }
    inFlight.current = true;
    setIsSubmitting(true);
    try {
      // No invoice ids: settle_client_payment allocates FIFO across the oldest
      // unpaid bills server-side.
      const res = await recordClientPayment(client.id, amt, paymentData.date, paymentData.notes, [], paymentData.paymentMethod);
      if (res?.success === false) {
        const cause = res.cause || res.error || 'The server gave no reason.';
        setPaymentFailure(cause); lateFailure(cause, amt);
      } else if (res?.repeatOf) {
        const words = repeatText(res.repeatOf, cur);
        if (!here.current) { addNotification(`${client.name}: ${words}`, 'info', 0); return; }
        setPaymentFailure(null); setCheckedNote(words);
        setPaymentData((d) => ({ ...d, amount: '' }));
        refetchSales?.(); loadHistory();
      } else {
        // Money-received posting to Cash & Bank happens in the DB
        // (trg_client_payments_post_ledger on client_payments).
        setSuccess(true);
        lateDone(`Payment of ${money(amt, cur, { paise: 'always' })} from ${client.name} ${res?.queued ? 'saved on this computer; it will sync when you are online.' : 'recorded.'}`);
        setTimeout(() => { if (here.current) navigate(-1); }, 1200);
      }
    } catch (err) {
      console.error('[clients] record payment failed:', err);
      setPaymentFailure(err); lateFailure(err, amt);
    } finally {
      inFlight.current = false;
      setIsSubmitting(false);
      setConfirming(false);
    }
  };

  if (loading) return <PageSkeleton cards={3} rows={8} />;

  if (!client) {
    return (
      <div className="flex min-h-[60vh] flex-col items-center justify-center p-12 text-center">
        <div className="mx-auto mb-3.5 grid h-12 w-12 place-items-center rounded-[14px] bg-bad-soft text-bad-text"><AlertCircle size={22} /></div>
        <h2 className="font-tight text-[18px] font-semibold">Client not found</h2>
        <p className="mb-5 mt-1 text-[13.5px] text-body">This client record may have been deleted.</p>
        <Button variant="secondary" onClick={() => navigate(-1)}>Back to Clients</Button>
      </div>
    );
  }

  if (editing) {
    return (
      <ClientForm client={client} addClient={addClient} updateClient={updateClient} onCancel={() => setEditing(false)} onReread={refetch}
        onSaved={() => { addNotification('Changes saved.', 'success'); setEditing(false); }} />
    );
  }

  // DB-maintained outstanding_balance (kept accurate by triggers), so this
  // matches the client list.
  const outstanding = Number(client?.outstanding_balance) || 0;
  const oldestAge = outstanding > 0 ? daysSince(facts?.oldestUnpaid) : null;
  const reminderRow = { ...client, _out: outstanding, _facts: facts };
  const amt = parseFloat(paymentData.amount);
  const unconfirmed = paymentFailure && classifyWrite(paymentFailure).maySaved;
  const th = 'px-3 py-2.5 text-left font-tight text-[12px] font-semibold text-mute border-b border-line whitespace-nowrap';
  const td = 'px-3 py-2.5 border-b border-sep align-middle';
  const balance = knownBalance(client);
  // What the page did before when the edit dialog finished, for edit and delete alike.
  // Closes on the server's answer; the receipts and people reload behind it.
  const paymentDone = (noun, res) => {
    setEditTarget(null);
    setDeleteTarget(null);
    if (noun === 'delete' && res?.queued) {
      // Desktop: only queued. Not deleted until the sync sends it and the
      // server agrees; the row shows "Deleting…" until then.
      checkQueue();
      addNotification('Deleting the payment. It is sent at the next sync; the balance changes once the server confirms.', 'info');
      return;
    }
    loadHistory();
    addNotification(noun === 'delete' ? 'Payment deleted. The balance was worked out again.' : 'Payment changed. The balance was worked out again.', 'success');
  };
  const refusedDeletes = [...queuedDeletes.refused.entries()];
  const receiptsMissing = !historyLoaded || !refundsLoaded;

  // ── Bills: Open / Edit (on Sales) / Delete (W1-W4, W7) ──
  // Deleting a bill needs the server (delete_sale): held offline on desktop.
  const offline = isElectron() && typeof navigator !== 'undefined' && navigator.onLine === false;
  const backHere = (rowId) => ({ to: `/clients/settle/${client.id}`, name: client.name, focusRow: rowId });
  const billMenuFor = (r) => {
    if (!canEdit) return null;
    const target = billTargetFor(r, { sales, invoices });
    if (!target) return null;
    const blocks = target.kind === 'sale'
      ? billBlocks(target.sale, { invoices, returnedSaleIds, canEdit: canEditSales, hold, offline })
      : null;
    return {
      target, blocks,
      label: target.kind === 'sale' ? `Bill ${billRef(target.sale.id)}` : `Invoice ${target.invoice.invoice_number || target.invoice.id}`,
      onOpen: (t) => (t.kind === 'sale'
        ? navigate('/sales', { state: { openSaleId: t.sale.id, back: backHere(r.id) } })
        : navigate(`/invoices/${encodeURIComponent(t.invoice.id)}`)),
      onEdit: (t) => navigate('/sales', { state: { editSaleId: t.sale.id, back: backHere(r.id) } }),
      onDelete: (t) => setDeleteBill(t.sale),
    };
  };
  const billDeleted = (sale) => {
    setDeleteBill(null);
    const n = new Set((sale.items || []).map(i => i.productId || i.product_id || i.id).filter(Boolean)).size;
    addNotification(`Bill ${billRef(sale.id)} deleted.${n ? ` ${n} ${n === 1 ? 'product is' : 'products are'} back in stock and` : ''} the balance was worked out again.`, 'success');
    // The balance and where the receipts sit both moved on the server.
    refetch?.();
    loadHistory();
  };
  // Delete client (W6): blocked while money is owed either way. The server
  // refuses it too (20270135), so an old screen or another device cannot.
  const clientDeleted = async (c) => {
    const res = await said(() => `Delete client ${c.name}`, deleteClient)(c.id);
    if (res && res.success === false) {
      const f = classifyWrite(res.error, { noun: 'delete' });
      return f.maySaved ? `Couldn't confirm the delete. It may have gone through; open Clients to check. (${f.detail})` : f.detail;
    }
    addNotification(res?.queued
      ? `${c.name} is taken off the Clients list on this computer. The server checks it at the next sync.`
      : `${c.name} was taken off the Clients list.`, 'success');
    if (here.current) navigate('/clients');
    return null;
  };

  return (
    <div className="flex flex-col pb-16">
      {/* ── Header ── */}
      <div className="m-rise mb-4 flex flex-wrap items-start gap-3.5" style={{ '--i': 0 }}>
        <div className="min-w-0">
          <button type="button" onClick={() => navigate(-1)} className="m-press inline-flex items-center gap-1 font-tight text-[13px] font-semibold text-body hover:text-ink">
            <ChevronLeft size={15} /> Clients
          </button>
          <h3 className="mt-2 flex flex-wrap items-center gap-2 font-tight text-[22px] font-semibold tracking-[-0.02em]">
            {client.name}
            {(client.gstin || client.gst_no) && <Pill className="font-semibold tabular-nums">{client.gstin || client.gst_no}</Pill>}
          </h3>
          <p className="mt-0.5 text-[13px] text-body">{[client.contact, client.phone, client.address].filter(Boolean).join(' · ') || 'No contact on file'}</p>
        </div>
        <div className="ml-auto flex flex-wrap gap-2">
          {outstanding > 0 && <Button variant="secondary" onClick={() => setReminding(true)}><MessageCircle /> Remind</Button>}
          {/* Web 2: only while the client is in advance, as Remind only while they owe. */}
          {outstanding < 0 && canRefund === true && (
            <Button variant="secondary" onClick={() => setPayingBack(true)} disabled={!online || hold.held}
              title={!online ? 'Paying back needs a connection.' : hold.held ? hold.reason : undefined}>
              <ArrowUpRight /> Pay back credit
            </Button>
          )}
          <Button variant="secondary" onClick={() => setViewing(true)} disabled={receiptsMissing}
            title={receiptsMissing ? 'Waits for this client’s payments to load' : undefined}><FileText /> Statement</Button>
          {canEdit && <Button variant="secondary" onClick={() => setEditing(true)}><Pencil /> Edit</Button>}
          {/* W5: rare actions live in More, away from Edit; Delete client in red. */}
          {canDeleteClient && (
            <RowMenu width={248} label="More actions"
              trigger={({ ref, onClick, open }) => (
                <Button ref={ref} variant="secondary" onClick={onClick} aria-haspopup="menu" aria-expanded={open} aria-label="More actions" title="More">
                  <MoreHorizontal />
                </Button>
              )}>
              {(close) => (
                <>
                  <MenuItem icon={Trash2} danger onClick={() => { close(); setDeletingClient(true); }}>Delete client</MenuItem>
                  <p className="px-3 pb-2 pt-0.5 text-[12px] leading-snug text-body">Takes {client.name} off your Clients list. You confirm on the next step.</p>
                </>
              )}
            </RowMenu>
          )}
        </div>
      </div>

      <SummaryStrip summary={summary} cur={cur} className="m-rise mb-[18px]" />

      <RefreshFailedStrip f={freshView} what="the latest" />
      <RefreshFailedStrip what="this client’s payments"
        f={{ error: historyError, savedCopy: historyLoaded, savedAt: null, updating: false, retry: loadHistory }} />
      <RefreshFailedStrip what="this client’s refunds"
        f={{ error: refundsError, savedCopy: refundsLoaded, savedAt: null, updating: false, retry: loadRefunds }} />
      {refusedDeletes.map(([pid, r]) => {
        const h = paymentHistory.find(x => x.id === pid);
        return (
          <div key={pid} role="alert" data-testid="delete-refused" className="mb-4 rounded-[14px] bg-bad-soft px-3.5 py-3 text-[13px] leading-normal text-bad-text">
            <b className="block font-tight text-[13.5px] font-semibold">
              Payment {h ? `of ${money(h.amount, cur)} on ${formatDate(h.date)} ` : ''}not deleted
            </b>
            The server refused the delete sent from this computer. Reason: <code className="rounded-md bg-surface px-1.5 py-px font-mono text-[12px] text-ink-2">{r.reason}</code>
            <span className="mt-1 block text-[12px]">
              {r.final ? 'It will not be tried again; Sync Diagnostics lists it.' : 'It stays in the sync queue and is tried again at the next sync; Sync Diagnostics lists it.'}
              {h ? ' The payment is back on the statement.' : ''}
            </span>
          </div>
        );
      })}
      <div className="grid items-start gap-5 lg:grid-cols-[1fr_340px]">
        {/* ── The statement ── */}
        <section className="relative m-rise min-w-0 overflow-hidden rounded-[14px] border border-line bg-surface" style={{ '--i': 2 }}>
          <RefreshBar on={!!(peopleFresh?.updating || salesFresh?.updating)} />
          <div className="flex flex-wrap items-center gap-2 border-b border-sep p-3">
            <label className="relative w-[220px] max-w-full">
              <Search size={14} className="pointer-events-none absolute left-3 top-1/2 -translate-y-1/2 text-mute" />
              <Input value={searchTerm} onChange={e => setSearchTerm(e.target.value)} placeholder="Search bill or note" className="h-8 pl-8 text-[12.5px]" aria-label="Search the statement" />
            </label>
            <Seg value={range} onChange={setRange} options={RANGES} ariaLabel="Period" />
            <Seg value={rowKind} onChange={setRowKind} options={[['ALL', 'All'], ['SALE', 'Bills'], ['PAYMENT', 'Payments']]} ariaLabel="Show" />
            <button type="button" onClick={() => setNewestFirst(v => !v)}
              className="m-press h-7 rounded-pill px-3 font-tight text-[12.5px] font-semibold text-ink-2 shadow-[inset_0_0_0_1px_var(--color-line)] hover:bg-tile">
              {newestFirst ? 'Newest first' : 'Oldest first'}
            </button>
            <span className="text-[12px] text-mute">
              {ledgerRowsView.length} {ledgerRowsView.length === 1 ? 'row' : 'rows'}
              {rowKind !== 'ALL' && ` · ${rowKind === 'PAYMENT' ? 'payments only' : 'bills only'} · owed today ${money(ledgerClosing, cur)}`}
            </span>
          </div>

          <div className="overflow-x-auto">
            <table className="w-full border-collapse text-[13px] text-ink">
              <thead>
                <tr>
                  <th className={th}>Date</th><th className={th}>Type</th><th className={th}>Reference</th>
                  <th className={cn(th, 'text-right')}>Billed</th><th className={cn(th, 'text-right')}>Received</th>
                  <th className={cn(th, 'text-right')}>Paid back</th>
                  <th className={cn(th, 'text-right')}>{rowKind === 'ALL' ? 'Balance' : rowKind === 'PAYMENT' ? 'Paid so far' : 'Billed so far'}</th>
                  <th className={cn(th, 'w-11 py-1.5 pl-0 pr-2', STICKY_ACTIONS)}><span className="sr-only">Actions</span></th>
                </tr>
              </thead>
              <tbody>
                {!receiptsMissing && ledgerHiddenBefore > 0 && !newestFirst && rowKind === 'ALL' && (
                  <BroughtForward date={rangeStart} hidden={ledgerHiddenBefore} amount={ledgerOpening} cur={cur} td={td} />
                )}

                {receiptsMissing ? (
                  <tr><td colSpan="8" className="py-16 text-center" data-testid="receipts-missing">
                    <div className="font-tight text-[14px] font-semibold">{historyError || refundsError ? 'Payments could not be loaded' : 'Loading payments…'}</div>
                    <div className="mt-1 text-[12.5px] text-mute">
                      {historyError || refundsError ? 'The statement and its balances need every payment and refund, so they are not shown. Use Try again above.' : 'The statement shows once every payment is in.'}
                    </div>
                  </td></tr>
                ) : ledgerRowsView.length === 0 ? (
                  <tr><td colSpan="8" className="py-16 text-center">
                    <div className="font-tight text-[14px] font-semibold">Nothing to show</div>
                    <div className="mt-1 text-[12.5px] text-mute">
                      {statementRows.length === 0 ? 'No bills or payments recorded yet.' : 'Try a wider period or another filter.'}
                    </div>
                  </td></tr>
                ) : ledgerRowsView.map(r => {
                  const isPay = r.type === 'PAYMENT';
                  const isRefund = r.type === 'REFUND';
                  const items = r.items || [];
                  const canOpen = !isPay && !isRefund && items.length > 0;
                  const open = expandedRow === r.id;
                  // Same gate the pencil had: a payment recorded against this client, and clients/edit.
                  const payTarget = paymentTargetFor(r, paymentHistory, canEdit);
                  return (
                    <React.Fragment key={r.id}>
                      <tr data-row-id={r.id} className={cn(canOpen && 'cursor-pointer', '[&>td]:transition-colors hover:[&>td]:bg-tile', (open || focusRow === r.id) && '[&>td]:bg-tile')}
                        onClick={() => canOpen && setExpandedRow(open ? null : r.id)}>
                        <td className={cn(td, 'whitespace-nowrap tabular-nums')}>{formatDate(r.date)}</td>
                        <td className={td}>{isPay ? <Pill tone="good">Payment</Pill>
                          : isRefund ? <Pill className="bg-out-soft text-out">Refund</Pill>
                          : <Pill>{r.type === 'INVOICE' ? 'Invoice' : r.type === 'RETURN' ? 'Return' : 'Sale'}</Pill>}</td>
                        <td className={td}>
                          <div className="flex min-w-0 items-center gap-2">
                            {canOpen && <ChevronRight size={13} className={cn('shrink-0 text-mute transition-transform', open && 'rotate-90')} />}
                            <span className="max-w-[240px] truncate">{r.description}</span>
                            {items.length > 0 && <Pill small>{items.length} item{items.length === 1 ? '' : 's'}</Pill>}
                          </div>
                        </td>
                        <td className={cn(td, 'text-right tabular-nums')}>{r.debit > 0 ? money(r.debit, cur) : <span className="text-faint">none</span>}</td>
                        <td className={cn(td, 'text-right tabular-nums', r.credit < 0 ? 'font-semibold text-out' : 'text-good-text')}>{r.credit !== 0 && r.credit != null ? money(r.credit, cur) : <span className="text-faint">none</span>}</td>
                        <td className={cn(td, 'text-right tabular-nums', r.paidBack > 0 && 'font-semibold text-out')}>{r.paidBack > 0 ? money(r.paidBack, cur) : <span className="text-faint">none</span>}</td>
                        <td className={cn(td, 'text-right font-tight font-semibold tabular-nums', rowKind !== 'ALL' && 'text-mute')}>
                          {rowKind === 'ALL' ? money(r.balance, cur) : money(runningShown.get(r.id) || 0, cur)}
                        </td>
                        {isRefund ? (
                          <td className={cn(td, 'w-11 py-1.5 pl-0 pr-2 text-right', STICKY_ACTIONS)}>
                            <RefundRowMenu refund={r.refund} cur={cur} isOwner={!!isOwner}
                              onPrint={setSlipRefund}
                              onShare={(f) => shareRefundSlip({ refund: f, clientName: client.name, phone: client.phone, shopName: businessProfile?.businessName || businessProfile?.name || '', cur })}
                              onDelete={setDeletingRefund} />
                          </td>
                        ) : (
                          <PaymentActionsCell className={cn(td, 'w-11 py-1.5 pl-0 pr-2 text-right')}
                            target={payTarget} deleting={isPay && queuedDeletes.pending.has(r.id)}
                            cur={cur} hold={hold} onEdit={setEditTarget} onDelete={setDeleteTarget}
                            bill={isPay ? null : billMenuFor(r)} />
                        )}
                      </tr>
                      {open && (
                        <tr>
                          <td colSpan="8" className="border-b border-sep bg-tile px-5 py-3">
                            <Eyebrow className="mb-2">Products on this bill</Eyebrow>
                            {items.map((it, i) => {
                              const qty = Number(it.quantity) || 0;
                              const rate = Number(it.rate) || 0;
                              return (
                                <div key={`${r.id}-${it.id || i}`} className="grid grid-cols-[1fr_auto_auto] gap-4 border-t border-sep py-1.5 text-[12.5px] first:border-0">
                                  <span>{it.name || '—'}</span>
                                  <span className="text-right tabular-nums text-mute">{qty} × {money(rate, cur)}</span>
                                  <span className="w-20 text-right font-medium tabular-nums">{money(qty * rate, cur)}</span>
                                </div>
                              );
                            })}
                          </td>
                        </tr>
                      )}
                    </React.Fragment>
                  );
                })}

                {!receiptsMissing && ledgerHiddenBefore > 0 && newestFirst && ledgerRowsView.length > 0 && rowKind === 'ALL' && (
                  <BroughtForward date={rangeStart} hidden={ledgerHiddenBefore} amount={ledgerOpening} cur={cur} td={td} />
                )}
              </tbody>

              {!receiptsMissing && statementRows.length > 0 && rowKind !== 'ALL' && !searchTerm.trim() && (
                <tfoot>
                  <tr className="font-tight text-[13px] font-semibold tabular-nums">
                    <td colSpan="3" className="border-t border-line px-3 py-3">
                      {rowKind === 'PAYMENT' ? 'Total received' : 'Total billed'}
                      <small className="ml-2 font-sans text-[12px] font-medium text-mute">
                        {ledgerRowsView.length} {ledgerRowsView.length === 1 ? 'entry' : 'entries'}{rangeStart ? ` from ${formatDate(rangeStart)}` : ', all time'}
                      </small>
                    </td>
                    <td className="border-t border-line px-3 py-3 text-right">{rowKind === 'SALE' ? money(shownTotal, cur) : ''}</td>
                    <td className="border-t border-line px-3 py-3 text-right text-good-text">{rowKind === 'PAYMENT' ? money(shownTotal, cur) : ''}</td>
                    <td className="border-t border-line px-3 py-3 text-right text-out">{rowKind === 'PAYMENT' && ledgerTotals.paidBack > 0 ? money(ledgerFiltered.reduce((t, x) => t + (x.paidBack || 0), 0), cur) : ''}</td>
                    <td className="border-t border-line px-3 py-3 text-right">{money(shownTotal, cur)}</td>
                    <td className="border-t border-line" />
                  </tr>
                </tfoot>
              )}
              {!receiptsMissing && statementRows.length > 0 && rowKind === 'ALL' && !searchTerm.trim() && (
                <tfoot>
                  <tr className="font-tight text-[13px] font-semibold tabular-nums">
                    <td colSpan="3" className="border-t border-line px-3 py-3">
                      Closing balance
                      {ledgerHiddenBefore > 0 && <small className="ml-2 font-sans text-[12px] font-medium text-mute">billed and received cover {formatDate(rangeStart)} onwards</small>}
                    </td>
                    <td className="border-t border-line px-3 py-3 text-right text-body">{money(ledgerTotals.debit, cur)}</td>
                    <td className="border-t border-line px-3 py-3 text-right text-body">{money(ledgerTotals.credit, cur)}</td>
                    <td className="border-t border-line px-3 py-3 text-right text-body">{money(ledgerTotals.paidBack, cur)}</td>
                    <td className={cn('border-t border-line px-3 py-3 text-right', ledgerClosing > 0.01 ? 'text-bad-text' : 'text-good-text')}>{money(ledgerClosing, cur)}</td>
                    <td className="border-t border-line" />
                  </tr>
                </tfoot>
              )}
            </table>
          </div>
        </section>

        {/* ── Owes you + Record a payment ── */}
        <div className="grid gap-3">
          <div className="m-rise rounded-[14px] border border-line bg-surface px-[18px] py-4" style={{ '--i': 2 }}>
            <div className="flex flex-wrap items-center justify-between gap-2">
              <Eyebrow>{outstanding < 0 ? 'Advance' : 'Owes you'}</Eyebrow>
              <SavedTag f={freshView} short />
            </div>
            <b className={cn('mt-1.5 block font-tight text-[30px] font-semibold leading-[1.1] tracking-[-0.03em] tabular-nums', outstanding > 0 ? 'text-bad-text' : 'text-good-text', hold.held && '!text-body')}>
              {money(Math.abs(outstanding), cur, { paise: 'always' })}
            </b>
            {hold.held && (
              <p className="mt-1.5 text-[12.5px] leading-snug text-body">
                {freshView?.savedAt ? `As saved on this computer at ${savedTime(freshView.savedAt)}. ` : ''}
                {hold.failed ? 'Not checked with the server since.' : 'Checking with the server.'}
              </p>
            )}
            <dl className="mt-3 grid grid-cols-[auto_1fr] gap-x-3 gap-y-1.5 text-[13px]">
              <dt className="text-mute">Bills not fully paid</dt><dd className="m-0 text-right font-medium text-ink-2">{clientInvoices.length}</dd>
              <dt className="text-mute">Oldest bill</dt><dd className="m-0 text-right font-medium text-ink-2">{oldestAge != null ? ageWords(oldestAge) : 'none'}</dd>
              <dt className="text-mute">Credit</dt><dd className="m-0 text-right font-medium text-ink-2">{creditWords(client, cur)}</dd>
            </dl>
          </div>

          <form onSubmit={startSubmit} className="m-rise rounded-[14px] border border-line bg-surface px-[18px] py-4" style={{ '--i': 3 }}>
            <h3 className="font-tight text-[14.5px] font-semibold">Record a payment</h3>
            <div className="mt-3 grid gap-3">
              <label className="block">
                <span className="mb-[5px] block text-[12px] font-medium text-ink-2">Date</span>
                <Input required type="date" value={paymentData.date} {...dateBounds()} disabled={confirming}
                  onChange={e => setPaymentData({ ...paymentData, date: e.target.value })} />
              </label>
              <div>
                <div className="mb-[5px] flex items-center justify-between">
                  <label htmlFor="acct-amount" className="text-[12px] font-medium text-ink-2">Amount</label>
                  {outstanding > 0 && !confirming && (
                    <button type="button" onClick={() => setPaymentData({ ...paymentData, amount: outstanding.toString() })}
                      className="font-tight text-[12.5px] font-semibold text-amber-text hover:underline underline-offset-4">
                      Fill {money(outstanding, cur)}
                    </button>
                  )}
                </div>
                <div className="flex h-[52px] items-center gap-2 rounded-xl px-4 shadow-[inset_0_0_0_1px_var(--color-line)] focus-within:shadow-[inset_0_0_0_2px_var(--color-ink)]">
                  <span className="font-tight text-[20px] text-mute">{cur}</span>
                  <input id="acct-amount" ref={amountRef} required type="number" step="0.01" placeholder="0" value={paymentData.amount} disabled={confirming}
                    onChange={e => setPaymentData({ ...paymentData, amount: e.target.value })}
                    className="w-full bg-transparent font-tight text-[26px] font-semibold tracking-[-0.02em] tabular-nums outline-none placeholder:text-faint" />
                </div>
              </div>
              <div>
                <span className="mb-[5px] block text-[12px] font-medium text-ink-2">Paid by</span>
                <Seg value={paymentData.paymentMethod} onChange={(v) => !confirming && setPaymentData({ ...paymentData, paymentMethod: v })} options={METHODS} ariaLabel="Paid by" />
              </div>
              <label className="block">
                <span className="mb-[5px] block text-[12px] font-medium text-ink-2">Notes</span>
                <Input value={paymentData.notes} disabled={confirming} placeholder="Cheque number or reference"
                  onChange={e => setPaymentData({ ...paymentData, notes: e.target.value })} />
              </label>
            </div>
            <p className="mt-2.5 text-[12px] text-mute">Goes to the oldest bills first, as today.</p>
            {paymentError && <p role="alert" className="mt-3 rounded-[10px] bg-bad-soft px-3 py-2 text-[12.5px] text-bad-text">{paymentError}</p>}
            <PaymentFailure error={paymentFailure} className="mt-3" onCheck={() => checkClientPayment(client.id)}
              onChecked={(result) => {
                setPaymentFailure(null);
                setCheckedNote(checkedText(result, cur));
                if (result.state === 'missing') return;
                setPaymentData((d) => ({ ...d, amount: '' }));
                refetchSales?.(); loadHistory();
              }} />
            {checkedNote && <p role="status" className="mt-3 rounded-[10px] bg-tile px-3 py-2 text-[12.5px] text-ink">{checkedNote}</p>}
            {success && <p role="status" className="mt-3 rounded-[10px] bg-good-soft px-3 py-2 text-[12.5px] font-semibold text-good-text">Payment recorded.</p>}
            {confirming ? (
              <div className="mt-3 rounded-xl bg-amber-soft px-3.5 py-3">
                <Eyebrow className="text-amber-text">Confirm payment</Eyebrow>
                <b className="mt-0.5 block font-tight text-[15px] font-semibold tabular-nums">{money(amt, cur, { paise: 'always' })} by {METHOD_LABEL[paymentData.paymentMethod] || paymentData.paymentMethod}</b>
                <small className="text-[12.5px] text-body">from {client.name}, dated {formatDate(paymentData.date)}</small>
                <div className="mt-2.5 flex gap-2">
                  <Button variant="secondary" onClick={() => setConfirming(false)} disabled={isSubmitting} className="bg-surface">Edit</Button>
                  <HeldButton held={hold.held} reason={hold.reason} className="flex-1">
                    <Button onClick={handleSubmit} disabled={isSubmitting} className="flex-1">{isSubmitting ? 'Saving…' : `Confirm ${money(amt, cur)}`}</Button>
                  </HeldButton>
                </div>
              </div>
            ) : (
              <HeldButton held={hold.held} reason={hold.reason} inlineReason className="w-full">
                <Button type="submit" size="lg" className="mt-3 w-full"
                  disabled={isSubmitting || !hasPermission('clients', 'edit') || success || unconfirmed}>
                  {Number.isFinite(amt) && amt > 0 ? `Record ${money(amt, cur)}` : 'Record payment'}
                </Button>
              </HeldButton>
            )}
          </form>
        </div>
      </div>

      {reminding && (
        <ReminderDialog client={reminderRow} cur={cur}
          shopName={businessProfile?.businessName || businessProfile?.name || ''} upi={businessProfile?.upi_id || ''}
          onClose={() => setReminding(false)} />
      )}

      <StatementViewer open={viewing} client={client} business={businessProfile || {}} rows={statementRows} today={today}
        initialRange={range} cur={cur} onClose={() => setViewing(false)} />

      {/* Editing a payment updates it in place and replays the client's
          allocations, so the outstanding balance follows without the payment
          disappearing from the statement. Its Delete opens the same Delete
          this payment? dialog as the row menu: one delete path. */}
      <EditPaymentDialog target={editTarget} clientName={client.name} cur={cur} balance={balance}
        editClientPayment={said((_id, { amount }) => `Change of a payment from ${client.name}, now ${money(amount, cur, { paise: 'always' })}`, editClientPayment)}
        onAskDelete={(t) => { setEditTarget(null); setDeleteTarget(t); }}
        onClose={() => setEditTarget(null)}
        onReread={async () => { await Promise.all([refetch(), loadHistory()]); }}
        onDone={paymentDone} />
      <DeletePaymentDialog target={deleteTarget} clientName={client.name} cur={cur} balance={balance}
        deleteClientPayment={said(() => `Delete the payment of ${money(deleteTarget?.amount, cur, { paise: 'always' })} from ${client.name}`, deleteClientPayment)}
        onClose={() => setDeleteTarget(null)}
        onReread={async () => { await Promise.all([refetch(), loadHistory()]); }}
        onDone={paymentDone} />
      <DeleteBillDialog sale={deleteBill} clientName={client.name} cur={cur} balance={balance}
        deleteSale={said(() => `Delete bill ${billRef(deleteBill?.id)} of ${client.name}`, deleteSale)}
        onClose={() => setDeleteBill(null)}
        onReread={async () => { await Promise.all([refetch(), refetchSales?.(), loadHistory()]); }}
        onDone={billDeleted} />
      {/* Cash return and refund (Web 2, Web 4, slip, toast). */}
      <PayBackCreditDialog open={payingBack} client={client} cur={cur}
        readLimit={() => readRefundLimit({ tenantId: currentTenantId, clientId: client.id })}
        payBack={async (f) => {
          const res = await refundClientCredit({ ...f, tenantId: currentTenantId, clientId: client.id });
          if (res?.error) lateFailure(res.error, f.amount, { what: 'Refund', way: 'to', noun: 'refund', first: 'look at their account before paying it back again' });
          else lateDone(`Refund of ${money(f.amount, cur, { paise: 'always' })} to ${client.name} recorded.`);
          return res;
        }}
        findRefund={async (rid) => { const rows = await loadRefunds(); return (rows || []).find((x) => x.id === rid) || null; }}
        onClose={() => setPayingBack(false)}
        onDone={(r) => {
          setPayingBack(false);
          loadRefunds();
          refetch?.();
          setRefundToast({ title: 'Refund paid.', text: refundToastText({ amount: r.amount, method: r.method, name: client.name }, cur), refund: r });
        }} />
      <DeleteRefundDialog refund={deletingRefund} clientName={client.name} cur={cur}
        deleteRefund={said(() => `Delete the refund of ${money(deletingRefund?.amount, cur, { paise: 'always' })} to ${client.name}`, (rid) => deleteClientRefund({ tenantId: currentTenantId, refundId: rid }))}
        onClose={() => setDeletingRefund(null)}
        onReread={async () => { await Promise.all([refetch(), loadRefunds()]); }}
        onDone={() => {
          setDeletingRefund(null);
          loadRefunds();
          refetch?.();
          addNotification(`Refund deleted. ${client.name} has the credit again and the cash book entry is off.`, 'success');
        }} />
      <RefundDoneToast toast={refundToast} onClose={() => setRefundToast(null)}
        onPrint={refundToast ? () => { setSlipRefund(refundToast.refund); setRefundToast(null); } : null} />
      {slipRefund && <RefundSlip refund={slipRefund} clientName={client.name} business={businessProfile || {}} onClose={() => setSlipRefund(null)} />}
      {deletingClient && (
        <DeleteClientDialog client={{ ...client, _out: outstanding }} cur={cur} onDelete={clientDeleted}
          onClose={() => setDeletingClient(false)}
          onCollect={() => { setDeletingClient(false); setTimeout(() => amountRef.current?.focus(), 0); }} />
      )}
    </div>
  );
};

const BroughtForward = ({ date, hidden, amount, cur, td }) => (
  <tr className="bg-tile">
    <td className={cn(td, 'whitespace-nowrap tabular-nums text-body')}>{formatDate(date)}</td>
    <td colSpan="5" className={cn(td, 'text-body')}>
      Balance brought forward
      <small className="ml-2 text-[12px] text-mute">{hidden} earlier {hidden === 1 ? 'entry' : 'entries'} not shown</small>
    </td>
    <td className={cn(td, 'text-right font-tight font-semibold tabular-nums')}>{money(amount, cur)}</td>
    <td className={td} />
  </tr>
);

/**
 * Another client in the address is another page: what was typed and any open dialog
 * belong to the client they were for.
 */
export default function ClientSettlementPage() {
  const { id } = useParams();
  return <ClientSettlement key={id} />;
}
