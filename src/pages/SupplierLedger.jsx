import React, { useEffect, useMemo, useState } from 'react';
import { NO_FRESHNESS, NO_HOLD } from '../lib/moneyGate';
import { useParams, useNavigate } from 'react-router-dom';
import { useAuth } from '../context/AuthContext';
import { useTenant } from '../context/TenantContext';
import { useNotifications } from '../context/NotificationContext';
import { usePeople } from '../hooks/usePeople';
import { usePurchases } from '../hooks/usePurchases';
import useSupplierBillsAnswer from '../hooks/useSupplierBillsAnswer';
import { RefreshFailedStrip, SavedTag } from '../components/UpdatingState';
import { useInventory } from '../hooks/useInventory';
import { useLateFailure } from '../hooks/useLateFailure';
import { PageSkeleton } from '../components/ui/States';
import { Button } from '../components/ui/button';
import { Input } from '../components/ui/input';
import { FilterPills } from '../components/ui/Tabs';
import { FigureStrip, Figure } from '../components/ui/FigureStrip';
import {
  ArrowLeft, Phone, Mail, MapPin, Box, Search, ChevronRight, ChevronDown, Info, User, FileText,
  Trash2, Pencil, Printer,
} from 'lucide-react';
import { formatDate, todayISOInAppTZ, cn } from '../lib/utils';
import { supplierLedgerFor, owedWithoutWaiting } from '../lib/supplierOwed';
import { refusedHold, waitingByLine, waitingForSupplier, withWaiting } from '../lib/waitingSupplierPayments';
import { WaitingPayments } from '../components/suppliers/WaitingPayments';
import { sharedNames, unplacedRows } from '../lib/supplierMatch';
import { dueOf } from '../lib/bills';
import { shadowSupplierStatement } from '../lib/rustcore/statementShadow';
import { billNoAll, billNoShort, billNumbers } from '../lib/billNumbers';
import { decorateBills } from './purchases/lib/register';
import { supplierDue, shortDay, decoratedSupplierBills, goneSupplierBills } from '../lib/supplierView';
import PaySupplierDialog from '../components/suppliers/PaySupplierDialog';
import { payHold, STOPPED } from '../components/suppliers/payOutcome';
import { usePayCheck } from '../hooks/usePayCheck';
import { useOpenedLines, useReadBeforePay } from '../hooks/useOpenedLines';
import { supplierKey } from '../lib/billPaymentNotes';
import { useSupplierPayCheck } from '../hooks/useSupplierPayCheck';
import { ON_THE_WAY } from '../lib/paymentOnTheWay';
import { EditPaymentDialog, DeletePaymentDialog } from '../components/suppliers/PaymentDialogs';
import { Pill, BillPill, Eyebrow, EmptyCard, GoneNote, WaitingNote, UncheckedNote, UnplacedNote, WarnBox, money, rupees, num2 } from '../components/suppliers/parts';
import { useWaitingPurchases } from '../hooks/useWaitingPurchases';
import DeletePurchaseDialog from '../components/suppliers/DeletePurchaseDialog';
import PaymentRowMenu from '../components/clients/PaymentRowMenu';
import { RowMenu, MenuItem } from '../components/ui/RowMenu';
import { isElectron } from '../lib/offline/hookAdapter';

/**
 * A supplier's ledger (web redesign, approved mockups suppliers-05 … 10).
 *
 * "Amount due" and "Closing balance" are one figure: the running ledger's
 * closing balance (lib/supplierOwed), the same "you owe" the Suppliers list
 * and the Dashboard show; Amount due is that balance when above 0. When the
 * unpaid credit bills alone add up to something else, the foot says why. Money writes are the existing server
 * functions, unchanged: settle_supplier_payment, settle_purchase_payment,
 * edit_supplier_payment, delete_supplier_payment, offset_supplier_credit_note.
 *
 * "Print statement" is the same window.print() of this page; the print styles
 * in index.css (.supplier-ledger-print, .no-print) hide the controls.
 */
const NONE_WAITING = [];

const SupplierLedger = () => {
  const { id } = useParams();
  const navigate = useNavigate();
  const { hasPermission } = useAuth();
  const { currentTenantId, businessProfile } = useTenant();
  const { addNotification, removeNotification } = useNotifications();
  const people = usePeople(currentTenantId);
  const { suppliers, loading: peoLoading } = people;
  const buys = usePurchases(currentTenantId);
  const { purchases, purchaseReturns, supplierPayments, waitingPayments = NONE_WAITING, takeBackPayment, paySupplier, payPurchase, offsetCreditNote, deleteSupplierPayment, editSupplierPayment, remove: removePurchase, refetch, loading: purLoading, freshness = NO_FRESHNESS, moneyHold = NO_HOLD } = buys;
  const [offsetting, setOffsetting] = useState(null);   // return id in flight
  const [offsetMsg, setOffsetMsg]   = useState(null);
  const { products, loading: invLoading } = useInventory(currentTenantId);
  // The Cash/Bank posting for a supplier payment is done by the database
  // (trg_supplier_payments_post_ledger), from the payment row itself. Nothing
  // on this page posts it.

  const loading = peoLoading || purLoading || invLoading;
  const [searchTerm, setSearchTerm] = useState('');
  const [paymentFilter, setPaymentFilter] = useState('ALL'); // ALL | BILL | PAY | RETURN
  const [expandedRow, setExpandedRow] = useState(null);
  // A busy supplier runs ~6 bills a month, so three years is ~400 ledger rows.
  // Opens on this month. Older entries are not lost — the brought-forward
  // row carries their balance in, so the running figures stay true.
  const [range, setRange] = useState('1M');       // 1M | 3M | FY | ALL
  const [newestFirst, setNewestFirst] = useState(false);

  // Deleting or changing a payment changes what a supplier is owed, so each
  // asks first and names the amount.
  const [deleteTarget, setDeleteTarget] = useState(null);
  const [editTarget, setEditTarget] = useState(null);
  // A bill (all its lines) being deleted: { bill, line: null }.
  const [deleteBill, setDeleteBill] = useState(null);

  // Pay: payTarget is one purchases row (a bill line) or null = pay the
  // supplier (the server spreads it over the oldest unpaid credit bills).
  const [payOpen, setPayOpen] = useState(false);
  const [payTarget, setPayTarget] = useState(null);
  const [payPrefill, setPayPrefill] = useState('');
  const { said } = useLateFailure(addNotification, () => refetch?.());   // an answer after the page was left
  const openPay = (purchase = null, prefill = '') => {
    if (payOpen) return;   // the buttons behind the dialog are within reach of Tab: one payment at a time
    setPayTarget(purchase);
    setPayPrefill(prefill);
    setPayOpen(true);
  };

  const isCredit = (pt) => ['CREDIT','UDHAAR','POST-CAPITAL'].includes(String(pt || '').toUpperCase());
  const isCash = (pt) => ['CASH','PAID'].includes(String(pt || '').toUpperCase());
  const cur = businessProfile?.currencySymbol || '₹';

  // 1. Resolve Supplier
  const supplier = useMemo(() => 
    (suppliers || []).find(s => s.id === id), 
    [suppliers, id]
  );

  // 2. Aggregate Data
  // The supplier's purchases, returns, payments, bills and the running ledger
  // all come from lib/supplierOwed (supplierLedgerFor), the one place that
  // builds them, so the closing balance here is the same "you owe" figure the
  // Suppliers list and the Dashboard show. The rules are the ones this page
  // had: rows belong by supplier_id or, on older rows with no id, by a name no
  // other supplier has (lib/supplierMatch); spent
  // (soft-deleted) advances are left out; a payment with no purchase_id is
  // on account; one physical bill (one purchases row per product) is grouped
  // into one bill by lib/bills; the ledger is one dated debit/credit list
  // with a running balance (buildSupplierLedger).
  const shared = useMemo(() => sharedNames(suppliers), [suppliers]);
  const ledger = useMemo(
    () => supplierLedgerFor(supplier, { purchases, purchaseReturns, supplierPayments }, shared),
    [supplier, purchases, purchaseReturns, supplierPayments, shared]);
  // Paid from this computer and not sent yet: off what is due and what can be paid, never in the ledger itself.
  const waitingHere = useMemo(() => waitingPayments.filter((w) => w.supplierId === supplier?.id), [waitingPayments, supplier]);
  const waits = waitingForSupplier(waitingHere, supplier?.id);
  const waitsOn = useMemo(() => waitingByLine(purchases || [], waitingHere, supplierPayments), [purchases, waitingHere, supplierPayments]);
  const sameName = !!supplier && shared.has(supplier.name);
  // Unpaid bills of an earlier supplier with this name, deleted since: not this one's.
  const answer = useSupplierBillsAnswer(currentTenantId, people, buys);
  const gone = useMemo(() => (!supplier || answer !== 'answered' ? []
    : goneSupplierBills(decoratedSupplierBills({ suppliers, purchases: (purchases || []).filter((p) => p.supplier_name === supplier.name), today: todayISOInAppTZ() }), suppliers)),
  [supplier, answer, suppliers, purchases]);
  const { supplierPurchases, supplierReturns, payments, onAccountPayments, bills, rows: ledgerRows } = ledger;

  // ── Period ───────────────────────────────────────────────────────────────
  // Start of the visible window, or null for the whole history.
  const rangeStart = useMemo(() => {
    if (range === 'ALL') return null;
    const now = new Date();
    const pad = (n) => String(n).padStart(2, '0');
    const fmt = (d) => `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`;
    if (range === '1M') return `${now.getFullYear()}-${pad(now.getMonth() + 1)}-01`;
    if (range === '3M') { const d = new Date(now); d.setMonth(d.getMonth() - 3); return fmt(d); }
    // Indian financial year — 1 April to 31 March. Matters here because this is
    // the window a GST filing or an audit is reconciled against.
    const fy = now.getMonth() >= 3 ? now.getFullYear() : now.getFullYear() - 1;
    return `${fy}-04-01`;
  }, [range]);

  // Balance carried into the window. A running balance depends on everything
  // before it, so a period view that started from zero would put a wrong
  // number on every visible line — the reason a statement of account always
  // opens with a brought-forward figure.
  const opening = useMemo(() => {
    if (!rangeStart) return 0;
    let bal = 0;
    ledgerRows.forEach(r => { if (String(r.date) < rangeStart) bal = r.balance; });
    return bal;
  }, [ledgerRows, rangeStart]);

  const inRange = useMemo(
    () => (rangeStart ? ledgerRows.filter(r => String(r.date) >= rangeStart) : ledgerRows),
    [ledgerRows, rangeStart]
  );
  const hiddenBefore = ledgerRows.length - inRange.length;

  // The filter now covers every row type. It used to be ALL/CASH/CREDIT and
  // applied to bills only, so picking CASH still showed every return and
  // payment — and the count beside it only ever counted purchases.
  const filteredRows = useMemo(() => {
    const q = searchTerm.trim().toLowerCase();
    return inRange.filter(r => {
      if (paymentFilter !== 'ALL' && r.kind !== paymentFilter) return false;
      if (!q) return true;
      const hay = [
        r.bill?.id, r.ret?.id, r.pay?.id, r.pay?.reference_no, r.pay?.note,
        ...(r.bill?.lines || []).map(x => x.id),
        ...(r.bill?.lines || []).map(x => x.bill_no),
        ...(r.bill?.lines || []).map(x => x.notes),
        ...(r.bill?.lines || []).map(x => (products || []).find(pr => pr.id === x.linked_product_id)?.name),
      ];
      return hay.some(v => String(v || '').toLowerCase().includes(q));
    });
  }, [inRange, searchTerm, paymentFilter, products]);

  const displayRows = useMemo(
    () => (newestFirst ? [...filteredRows].reverse() : filteredRows),
    [filteredRows, newestFirst]
  );

  // Closing is always the balance across ALL history, never just the window —
  // what the supplier is owed today does not change because you looked at a
  // narrower period.
  // A credit note is money the supplier owes back, not a smaller payable. How
  // much of each has been offset is derived from the CREDIT_NOTE payment rows
  // themselves rather than a flag, so the two can never drift apart.
  const creditNotes = useMemo(() => supplierReturns.map(r => {
    const used = payments
      .filter(p => p.note === `Credit note ${r.id}` && !p.deleted_at)
      .reduce((s, p) => s + Number(p.amount || 0), 0);
    const total = Number(r.total_amount || 0);
    return { ...r, used, open: Math.max(0, total - used), total };
  }), [supplierReturns, payments]);

  const openCredit = creditNotes.reduce((s, c) => s + c.open, 0);

  const runOffset = async (returnId) => {
    setOffsetting(returnId); setOffsetMsg(null);
    const { success, applied, error } = await offsetCreditNote(returnId);
    setOffsetting(null);
    setOffsetMsg(success
      ? { ok: true,  text: `${cur}${Math.round(applied).toLocaleString('en-IN')} offset against open bills.` }
      : { ok: false, text: error?.message || 'Could not offset this credit note.' });
  };

  // The one "you owe" figure (lib/supplierOwed): the closing balance.
  const closing = ledger.closing;
  // Debit/credit columns total the visible period — a statement's totals should
  // add up to the lines printed beneath them. The balance beside them stays
  // all-time, which is why the carried-forward row has to be on screen.
  const ledgerTotals = useMemo(() => ({
    debit:  inRange.reduce((s, r) => s + r.debit, 0),
    credit: inRange.reduce((s, r) => s + r.credit, 0),
  }), [inRange]);
  // The Rust core's second opinion (lib/rustcore/statementShadow): shows and changes nothing.
  const ledgerRead = !!supplier && !loading;
  useEffect(() => {
    if (ledgerRead) shadowSupplierStatement(currentTenantId, ledger, rangeStart, { opening, closing, ...ledgerTotals });
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [ledgerRead, ledger, rangeStart]);

  const metrics = useMemo(() => {
    const amt = (p) => Number(p.total_amount ?? p.total_cost ?? 0);
    const total = supplierPurchases.reduce((s, p) => s + amt(p), 0);
    const cashPaid = supplierPurchases.filter(p => isCash(p.payment_type)).reduce((s, p) => s + amt(p), 0);
    const creditTotal = supplierPurchases.filter(p => isCredit(p.payment_type)).reduce((s, p) => s + amt(p), 0);
    // Count bills, not purchases rows. A five-product bill is one purchase to
    // the shopkeeper, and the ledger beside this now says so — leaving these
    // on row counts made the card read "5 purchases" against 4 ledger lines,
    // and pulled the average down to a per-product figure nobody buys at.
    const count = bills.length;
    const avg = count > 0 ? total / count : 0;
    const lineCount = supplierPurchases.length;
    const last = supplierPurchases[0]?.date;
    const totalReturns = supplierReturns.reduce((s, r) => s + Number(r.total_amount || 0), 0);
    const net = total - totalReturns;
    const totalPaid = payments.reduce((s, p) => s + Number(p.amount || 0), 0);
    // Amount due is the ledger's closing balance when above 0 (owner rule: one
    // "you owe" figure everywhere). What the unpaid credit bills add up to on
    // their own is kept as `billsDue`, only to explain a difference.
    const payable = owedWithoutWaiting(ledger.closing, waits).owed;
    const billsDue = supplierPurchases
      .filter(p => isCredit(p.payment_type))
      .reduce((s, p) => s + Math.max(0, amt(p) - Number(p.paid_amount || 0)), 0);

    return { total, count, avg, last, payable, billsDue, cashPaid, creditTotal, totalReturns, net, totalPaid, lineCount };
  }, [supplierPurchases, supplierReturns, payments, bills, ledger.closing, waits]);


  // Read-only, for the header pill and the line Pay dialog: each bill's due
  // date and state by the Purchases register's rule.
  const today = todayISOInAppTZ();
  const decoratedBills = useMemo(
    () => (supplier ? withWaiting(decorateBills(bills, { suppliers: [supplier], payments, today }), waitsOn, waitingHere) : []),
    [bills, supplier, payments, today, waitsOn, waitingHere]);
  // A payment on one bill line without a plain yes: the bill is read again before it is paid again.
  const waiting = useWaitingPurchases(currentTenantId, { purchases, suppliers, refetch }).filter((w) => w.key && w.key === supplier?.id);   // said, never counted or paid
  const { payLine: sendLinePayment, hold: holdBills, checkPaid, askLost, isHeld, onTheWay, reading: payReading } = usePayCheck({
    tenantId: currentTenantId, purchases, bills: decoratedBills, payPurchase, refetch, notify: addNotification, unnotify: removeNotification,
    onRead: () => {}, payName: 'Pay',
  });
  const { pay, ask, recheck } = useSupplierPayCheck({
    tenantId: currentTenantId, supplierPayments, paySupplier, refetch, notify: addNotification, unnotify: removeNotification,
    nameOf: (sid) => (suppliers || []).find((x) => x.id === sid)?.name || 'this supplier',
    onShown: (ids) => { if (ids.includes(id)) { setPayOpen(false); setPayTarget(null); } },
  });
  const payFollows = useReadBeforePay({
    tenantId: currentTenantId, opened: payOpen ? payTarget?.id || supplier?.id : null, readAgain: refetch,
    ...(payTarget ? { about: [payTarget.id, supplierKey(supplier?.id)] } : { supplier: supplier?.id }),
  });
  useOpenedLines({ tenantId: currentTenantId, opened: supplier?.id, about: [supplierKey(supplier?.id)], purchases, supplierPayments, readAgain: refetch, supplier: supplier?.id });
  useOpenedLines({ tenantId: currentTenantId, opened: expandedRow, about: (bills.find((b) => b.id === expandedRow)?.lines || []).map((l) => l.id), purchases, supplierPayments });
  const payThem = (p) => pay(p, { askFirst: async () => STOPPED[await askLost((purchases || []).filter((x) => x.supplier_id === p.supplierId), { amount: p.amount })] });
  // The line is held before anything is asked: no question about a payment still on its way.
  const payOnLine = async (p) => {
    const held = await holdBills([{ id: p.purchaseId }], p.supplierId);
    if (!held) return { stopped: `Nothing was sent: ${ON_THE_WAY}.` };
    try { return await sendOnLine({ ...p, by: held.by }); } finally { held.letGo(); }
  };
  const sendOnLine = async (p) => {
    const theirs = await ask(p.supplierId, { amount: p.amount });
    if (theirs.say !== 'go') return { stopped: theirs.words };
    const answer = await askLost((purchases || []).filter((x) => x.id === p.purchaseId), { amount: p.amount, slices: [p] });
    if (answer !== 'go') return { stopped: STOPPED[answer] };
    const res = await sendLinePayment(p);
    checkPaid();
    return res;
  };
  const billById = useMemo(() => new Map(decoratedBills.map(b => [b.id, b])), [decoratedBills]);
  const due = useMemo(() => supplierDue(decoratedBills), [decoratedBills]);
  // Unpaid credit bills: the bills "Amount due" above is made of.
  const unpaidCredit = useMemo(() => decoratedBills.filter(b => isCredit(b.payment_type) && b.due > 0.01)
    .sort((a, b) => String(a.date).localeCompare(String(b.date))), [decoratedBills]);
  const onAccountTotal = onAccountPayments.reduce((s, p) => s + Number(p.amount || 0), 0);

  if (loading) return <PageSkeleton cards={3} rows={8} />;

  if (!supplier) {
    return (
      <div className="flex min-h-[60vh] items-center justify-center p-8">
        <div className="w-full max-w-md">
          <EmptyCard icon={Info} title="Supplier not found" text="This supplier record was deleted or is no longer available.">
            <Button onClick={() => navigate(-1)}>Back to Suppliers</Button>
          </EmptyCard>
        </div>
      </div>
    );
  }

  const canPay = hasPermission('purchases', 'edit') !== false;
  const ref8 = (id) => `#${(id || '').slice(-8).toUpperCase()}`;
  const billRef = (b) => billNoShort(b) || ref8(b?.id);
  const lineName = (x) => (products || []).find(pr => pr.id === x?.linked_product_id)?.name || x?.notes || '';
  const amountWords = (n) => num2(n);
  const contact = [
    [User, supplier.contact_person], [Phone, supplier.phone], [Mail, supplier.email],
    [MapPin, supplier.address], [FileText, supplier.gstin ? `GSTIN ${supplier.gstin}` : null],
  ].filter(([, v]) => v);
  // The bill line now on the list. One taken off it stays shown, and is not paid:
  // no target would mean a payment on the whole account.
  const payLine = payTarget && purchases?.find(p => p.id === payTarget.id);
  const payTargetBill = payTarget ? decoratedBills.find(b => b.lines.some(l => l.id === payTarget.id)) : null;

  const th = 'px-2.5 py-2.5 text-left font-tight text-[12px] font-semibold text-mute border-b border-line whitespace-nowrap first:pl-4 last:pr-3.5';
  // A long bill number breaks instead of widening the table. One with more than 20
  // characters in a row also lets its column get as narrow as the table needs.
  const longNo = (no) => cn('inline-block max-w-[280px] align-bottom', /\S{21}/.test(no) ? 'min-w-[120px] wrap-anywhere' : 'break-words');
  const td = 'px-2.5 py-[11px] border-b border-sep align-top text-[13px] first:pl-4 last:pr-3.5';
  // On screen the columns use shop words; the printed statement keeps Debit,
  // Credit and Balance.
  const colHead = (screen, print, className) => (
    <th className={cn(th, className)}><span className="print:hidden">{screen}</span><span className="hidden print:inline">{print}</span></th>
  );
  const broughtForward = (
    <tr className="[&>td]:bg-tile">
      <td className={cn(td, 'whitespace-nowrap text-[12.5px] text-body')}>{shortDay(rangeStart)}</td>
      <td colSpan="4" className={cn(td, 'text-[12.5px] text-body')}>
        <b className="font-tight font-semibold text-ink-2">Balance brought forward</b> · {hiddenBefore} earlier {hiddenBefore === 1 ? 'entry' : 'entries'} not shown
      </td>
      <td className={cn(td, 'text-right font-tight font-semibold tabular-nums')}>{amountWords(opening)}</td>
      <td className={cn(td, 'no-print')} />
    </tr>
  );

  return (
    <div className="flex flex-col pb-16">
      <RefreshFailedStrip f={freshness} what="the latest" />
      {freshness.savedCopy && !freshness.error && <p className="mb-3"><SavedTag f={freshness} /></p>}
      {/* Header: back, name, pills, As of, Print statement, Record payment */}
      <div className="m-rise mb-[18px] flex flex-wrap items-center gap-3.5" style={{ '--i': 0 }}>
        <button type="button" onClick={() => navigate(-1)}
          className="no-print m-press inline-flex items-center gap-1.5 font-tight text-[13px] font-semibold text-body hover:text-ink">
          <ArrowLeft size={15} /> Suppliers
        </button>
        <h3 className="min-w-0 truncate font-tight text-[20px] font-semibold tracking-[-0.02em]">{supplier.name}</h3>
        <span className="flex items-center gap-1.5">
          {due.pill && <BillPill pill={due.pill} />}
          <Pill>Active supplier</Pill>
        </span>
        <div className="ml-auto flex items-center gap-2">
          <span className="mr-1 text-[12px] text-mute">As of {formatDate(today)}</span>
          <Button variant="secondary" className="no-print" onClick={() => window.print()}><Printer /> Print statement</Button>
          {metrics.payable > 0 && canPay && (
            <Button className="no-print gap-2.5 tabular-nums" onClick={() => openPay()}>
              Record payment <span>{rupees(metrics.payable, cur)}</span>
            </Button>
          )}
        </div>
      </div>

      <div className="m-rise -mt-2 mb-[18px] flex flex-wrap items-center gap-x-[18px] gap-y-1.5 text-[13px] text-ink-2" style={{ '--i': 0 }}>
        {contact.length ? contact.map(([Icon, v], i) => (
          <span key={i} className="inline-flex items-center gap-1.5 tabular-nums"><Icon size={14} strokeWidth={1.8} className="text-mute" />{v}</span>
        )) : <span className="text-mute">No contact details on file</span>}
      </div>

      {sameName && (
        <WarnBox className="no-print mb-4">
          Another supplier is also called {supplier.name}. This page shows only what was recorded for this one.
          <UnplacedNote unplaced={unplacedRows(purchases, suppliers).filter((u) => u.name === supplier.name)} cur={cur} />
        </WarnBox>
      )}

      {gone.length > 0 && <WarnBox className="no-print mb-4"><GoneNote gone={gone} cur={cur} /></WarnBox>}
      <WaitingPayments waiting={waitingHere} suppliers={suppliers} onReadAgain={refetch} onTakeBack={takeBackPayment} />
      {waiting.length > 0 && <WarnBox className="no-print mb-4"><WaitingNote waiting={waiting} figure="Amount due" cur={cur} /></WarnBox>}
      {supplier && answer === 'failed' && (
        <div className="no-print mb-4"><UncheckedNote what={`for unpaid bills of an earlier ${supplier.name}`} onReadAgain={() => { people.refetch?.(); refetch?.(); }} /></div>
      )}

      <div className="supplier-ledger-print">
        <FigureStrip cols={4} className="m-rise mb-5 print:[&_small]:whitespace-normal" style={{ '--i': 1 }}>
          <Figure label="Amount due" value={<span className={metrics.payable > 0 ? 'text-bad-text' : 'text-good-text'}>{money(metrics.payable, cur)}</span>}
            sub={metrics.payable > 0
              ? `${unpaidCredit.length} unpaid credit ${unpaidCredit.length === 1 ? 'bill' : 'bills'}${unpaidCredit[0] ? ` · oldest ${shortDay(unpaidCredit[0].date)}` : ''}`
              : waits > 0 ? `after ${money(waits, cur)} waiting to send` : 'Settled'} />
          <Figure label="Closing balance" value={money(closing, cur)}
            sub={Math.abs(closing - metrics.billsDue) > 0.01
              ? [metrics.totalReturns > 0.01 ? `less ${money(metrics.totalReturns, cur)} in returns` : null,
                 onAccountPayments.length > 0 ? `less ${money(onAccountTotal, cur)} on account` : null].filter(Boolean).join(' · ') || 'the running ledger below'
              : 'the running ledger below'} />
          <Figure label="Total purchased" value={rupees(metrics.total, cur)}
            sub={`${metrics.count} ${metrics.count === 1 ? 'bill' : 'bills'}${metrics.lineCount > metrics.count ? ` · ${metrics.lineCount} products` : ''}`} />
          <Figure label="Payments made" value={<span className="text-good-text">{rupees(metrics.totalPaid, cur)}</span>}
            sub="all time, not counting cash bills" />
        </FigureStrip>

        <div className="ledger-panel m-rise overflow-hidden rounded-[14px] border border-line bg-surface" style={{ '--i': 2 }}>
          <div className="no-print flex flex-wrap items-center gap-2 border-b border-sep px-3.5 py-3">
            <FilterPills ariaLabel="Period" value={range} onChange={(v) => { setRange(v); setExpandedRow(null); }}
              items={[{ key: '1M', label: 'Month' }, { key: '3M', label: '3 months' }, { key: 'FY', label: 'This FY' }, { key: 'ALL', label: 'All' }]} />
            <span className="mx-1 h-5 w-px bg-line" aria-hidden="true" />
            <FilterPills ariaLabel="Show" value={paymentFilter} onChange={(v) => { setPaymentFilter(v); setExpandedRow(null); }}
              items={[{ key: 'ALL', label: 'All' }, { key: 'BILL', label: 'Bills' }, { key: 'PAY', label: 'Payments' }, { key: 'RETURN', label: 'Returns' }]} />
            {/* A shopkeeper wants today at the top; an accountant reading a
                statement wants it to run forwards. Neither is wrong. */}
            <button type="button" onClick={() => setNewestFirst(v => !v)}
              title={newestFirst ? 'Showing newest first' : 'Showing oldest first'}
              className="m-press inline-flex items-center gap-1.5 whitespace-nowrap rounded-pill px-3 py-1.5 font-tight text-[12.5px] font-semibold text-ink-2 shadow-[inset_0_0_0_1px_var(--color-line)] hover:bg-tile">
              {newestFirst ? 'Newest first' : 'Oldest first'} <ChevronDown size={14} className={newestFirst ? 'rotate-180' : ''} />
            </button>
            <label className="relative ml-auto w-[220px] max-w-full">
              <Search size={15} className="pointer-events-none absolute left-3 top-1/2 -translate-y-1/2 text-mute" />
              <Input value={searchTerm} onChange={e => setSearchTerm(e.target.value)} placeholder="Bill no., product or note"
                aria-label="Search the ledger" className="pl-9" />
            </label>
          </div>

          <div className="overflow-x-auto overflow-y-auto">
            <table className="w-full border-collapse text-ink">
              <thead>
                <tr>
                  <th className={th}>Date</th>
                  <th className={th}>Type</th>
                  <th className={th}>Reference</th>
                  {colHead('Billed', 'Debit', 'text-right')}
                  {colHead('Paid or returned', 'Credit', 'text-right')}
                  {colHead('You owe', 'Balance', 'text-right')}
                  <th className={cn(th, 'no-print w-16')}><span className="sr-only">Actions</span></th>
                </tr>
              </thead>
              <tbody>
                {/* Balance carried into the window. Without it every figure in
                    the balance column would be understated by whatever the
                    hidden history left behind. */}
                {hiddenBefore > 0 && !newestFirst && broughtForward}
                {displayRows.length === 0 ? (
                  <tr>
                    <td colSpan="7" className="px-4 py-20 text-center">
                      <Box size={40} strokeWidth={1.4} className="mx-auto mb-3 text-faint" />
                      <h4 className="font-tight text-[16px] font-semibold">No transactions</h4>
                      <p className="mt-1 text-[13px] text-body">
                        {ledgerRows.length === 0
                          ? 'This supplier has no recorded purchases yet.'
                          : hiddenBefore === ledgerRows.length
                            ? 'Nothing in this period — try a wider range.'
                            : 'Nothing matches this filter.'}
                      </p>
                    </td>
                  </tr>
                ) : displayRows.map((r, i) => {
                  const key = `${r.kind}-${r.bill?.id || r.ret?.id || r.pay?.id}-${i}`;
                  const bal = <td className={cn(td, 'text-right font-tight font-semibold tabular-nums whitespace-nowrap', r.balance > 0.01 ? 'text-ink' : 'text-mute')}>{amountWords(r.balance)}</td>;

                  // ── Bill ──────────────────────────────────────────────
                  if (r.kind === 'BILL') {
                    const b = r.bill;
                    const bDue = billById.get(b.id)?.due ?? b.due;   // without what waits to be sent
                    const bWaits = billById.get(b.id)?.waitingPay || 0;
                    const multi = b.lines.length > 1;
                    const expanded = expandedRow === b.id;
                    const names = b.lines.map(x => (products || []).find(pr => pr.id === x.linked_product_id)?.name).filter(Boolean);
                    return (
                      <React.Fragment key={key}>
                        <tr onClick={() => { if (!multi) return; setExpandedRow(expanded ? null : b.id); }}
                          className={cn('[&>td]:transition-colors [&>td]:duration-(--dur-press)', multi && 'cursor-pointer', expanded ? '[&>td]:bg-amber-soft' : 'hover:[&>td]:bg-tile')}>
                          <td className={cn(td, 'whitespace-nowrap tabular-nums')}>{shortDay(b.date)}</td>
                          <td className={td}><Pill>Bill</Pill></td>
                          <td className={td}>
                            <span className="inline-flex flex-wrap items-center gap-1.5 font-tight text-[13.5px] font-semibold">
                              {multi && (
                                <span className="grid h-5 w-5 place-items-center rounded-md text-mute">
                                  <ChevronRight size={13} className={cn('transition-transform duration-(--dur-press)', expanded && 'rotate-90')} />
                                </span>
                              )}
                              <span className={cn(longNo(billRef(b)), 'tabular-nums')} title={billNumbers(b).length > 1 ? `Bill numbers: ${billNoAll(b)}` : undefined}>{billRef(b)}</span>
                              {multi && <span className="rounded-pill bg-well px-[7px] py-px text-[11px] text-ink-2">{b.lines.length} items</span>}
                              {bWaits > 0 && <span className="no-print rounded-pill bg-amber-soft px-[7px] py-px text-[11px] tabular-nums text-amber-text">{money(bWaits, cur)} waiting</span>}
                              {bDue > 0.01 && <span className="rounded-pill bg-bad-soft px-[7px] py-px text-[11px] tabular-nums text-bad-text">due {Math.round(bDue).toLocaleString('en-IN')}</span>}
                              {/* Single-product bill: pay it right here. Multi
                                  product bills pay per line inside the detail,
                                  since the money lands on different rows. */}
                              {!multi && bDue > 0.01 && canPay && (
                                <Button size="xs" variant="dark" className="no-print ml-1 h-6 px-2.5 text-[12px]"
                                  onClick={(e) => { e.stopPropagation(); openPay(b.lines[0], bDue); }}>Pay</Button>
                              )}
                            </span>
                            {(multi && expanded && bDue > 0.01) ? (
                              <small className={cn('block text-[12px] text-mute', multi && 'pl-[26px]')}>Pay the lines still open, below</small>
                            ) : names.length > 0 && (
                              <small className={cn('block max-w-[320px] truncate text-[12px] text-mute', multi && 'pl-[26px]')}>
                                {names.slice(0, 3).join(', ')}{names.length > 3 ? ` +${names.length - 3}` : ''}
                              </small>
                            )}
                            {r.atBill > 0.01 && (
                              <small className={cn('block text-[12px] font-semibold text-good-text', multi && 'pl-[26px]')}>
                                {money(r.atBill, cur)} paid at bill · {b.payment_type || 'CASH'}
                              </small>
                            )}
                          </td>
                          <td className={cn(td, 'text-right font-tight tabular-nums whitespace-nowrap')}>{amountWords(r.debit)}</td>
                          {/* Money handed over at the counter belongs to the
                              bill, not to a second row that cancels it. */}
                          <td className={cn(td, 'text-right font-tight tabular-nums whitespace-nowrap')}>
                            {r.credit > 0.01 ? <span className="text-good-text">{amountWords(r.credit)}</span> : <span className="text-faint">—</span>}
                          </td>
                          {bal}
                          <td className={cn(td, 'no-print py-2 text-right')} onClick={(e) => e.stopPropagation()}>
                            {/* Edit opens the bill on Purchases and comes back
                                here; Delete is delete_purchase (stock, batch,
                                balance and the bill's own cash taken back). */}
                            {canPay && (
                              <RowMenu label={`Actions for bill ${billRef(b)}`} width={220}>
                                {(close) => (
                                  <>
                                    <MenuItem icon={Pencil} hint="on Purchases" onClick={() => { close(); if (payOpen) return; navigate('/purchases', { state: { editBillId: b.id, back: { to: `/suppliers/ledger/${supplier.id}` } } }); }}>Edit bill</MenuItem>
                                    <MenuItem icon={Trash2} danger onClick={() => { close(); if (!payOpen) setDeleteBill({ bill: { ...b, supplier_name: supplier.name }, line: null }); }}>Delete bill</MenuItem>
                                  </>
                                )}
                              </RowMenu>
                            )}
                          </td>
                        </tr>

                        {expanded && b.lines.map(x => {
                          const lineAmt = Number(x.total_amount ?? x.total_cost ?? 0);
                          const lineQty = Number(x.quantity ?? 0);
                          const lineDue = Math.max(0, lineAmt - Number(x.paid_amount || 0) - (waitsOn.get(x.id) || 0));
                          return (
                            <tr key={`${key}-${x.id}`} className="bill-detail [&>td]:bg-[#FCFBF9] hover:[&>td]:bg-[#F8F6F2]">
                              <td className={cn(td, 'py-[7px]')} />
                              <td colSpan="2" className={cn(td, 'border-l-2 border-l-amber py-[7px]')}>
                                <span className="block font-medium">{lineName(x) || '—'}</span>
                                <small className="block text-[12px] tabular-nums text-mute">
                                  {lineQty} × {cur}{(lineQty > 0 ? lineAmt / lineQty : 0).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })} · line {(x.id || '').slice(-6).toUpperCase()}
                                  {billNumbers(b).length > 1 && (x.bill_no ? <> · Bill no. <span className={longNo(x.bill_no)}>{x.bill_no}</span></> : ' · No bill no.')}
                                  {x.notes && lineName(x) !== x.notes ? ` · ${x.notes}` : ''}
                                </small>
                              </td>
                              <td className={cn(td, 'py-[7px] text-right font-tight tabular-nums whitespace-nowrap')}>{amountWords(lineAmt)}</td>
                              <td colSpan="3" className={cn(td, 'py-[7px] text-right whitespace-nowrap')}>
                                {lineDue > 0.01 ? (
                                  <span className="inline-flex items-center gap-1.5">
                                    <span className="rounded-pill bg-bad-soft px-[7px] py-px font-tight text-[11px] font-semibold tabular-nums text-bad-text">due {Math.round(lineDue).toLocaleString('en-IN')}</span>
                                    {canPay && (
                                      <Button size="xs" variant="secondary" className="no-print h-6 px-2.5 text-[12px]"
                                        onClick={(e) => { e.stopPropagation(); openPay(x, lineDue); }}>Pay</Button>
                                    )}
                                  </span>
                                ) : waitsOn.get(x.id) ? <Pill>Payment waiting to send</Pill> : <Pill tone="good">Settled</Pill>}
                              </td>
                            </tr>
                          );
                        })}
                      </React.Fragment>
                    );
                  }

                  // ── Payment ───────────────────────────────────────────
                  if (r.kind === 'PAY') {
                    // One handover can settle several bills. It is still one
                    // payment: show the total, and what it covered.
                    const many = (r.allocations?.length || 0) > 1;
                    const ref = r.onAccount ? 'On account' : many ? `${r.allocations.length} bills` : billRef(r.bill);
                    const method = r.pay?.payment_method || 'CASH';
                    const sub = [r.onAccount ? method : `${method} · settlement`, r.pay?.reference_no ? `ref ${r.pay.reference_no}` : null].filter(Boolean).join(' · ');
                    return (
                      <tr key={key} className="group/pay hover:[&>td]:bg-tile [&>td]:transition-colors [&>td]:duration-(--dur-press)">
                        <td className={cn(td, 'whitespace-nowrap tabular-nums')}>{shortDay(r.date)}</td>
                        <td className={td}><Pill tone="good">{r.atBill ? 'Paid' : 'Payment'}</Pill></td>
                        <td className={td}>
                          <span className="font-tight text-[13.5px] font-semibold tabular-nums">
                            <span className={longNo(ref)}>{ref}</span>
                            {/* Which line took the money, when it is one bill
                                of several lines and not the one it is named after. */}
                            {r.lineRef && <span className="ml-1.5 font-sans text-[12px] font-medium text-mute">· {r.lineRef}</span>}
                          </span>
                          {many && (
                            <small className="block text-[12px] leading-tight text-mute">
                              {r.allocations.map(a => `#${String(a.purchaseId || '').slice(-6).toUpperCase()} ${money(a.amount, cur)}`).join(' · ')}
                            </small>
                          )}
                          <small className="block text-[12px] text-mute">{sub}</small>
                        </td>
                        <td className={cn(td, 'text-right text-faint')} />
                        <td className={cn(td, 'text-right font-tight tabular-nums whitespace-nowrap text-good-text')}>{amountWords(r.credit)}</td>
                        {bal}
                        <td className={cn(td, 'no-print whitespace-nowrap py-2 text-right')}>
                          {/* Only a real receipt can be changed or removed. Money
                              paid at the counter belongs to its bill and is undone
                              by editing that bill, not here. */}
                          {/* Same ⋮ as a client payment: Edit payment, Delete
                              payment, greyed with the reason while the figures
                              are a saved copy. Purchases edit right only. */}
                          {r.pay?.id && canPay && (
                            <PaymentRowMenu target={{ id: r.pay.id, amount: r.credit, date: r.date }} cur={cur} hold={moneyHold}
                              onEdit={() => !payOpen && setEditTarget({ id: r.pay.id, amount: r.credit, date: r.date, method })}
                              onDelete={() => !payOpen && setDeleteTarget({ id: r.pay.id, amount: r.credit, date: r.date, method, many: r.allocations?.length || 1, ref: r.onAccount ? null : billRef(r.bill) })} />
                          )}
                        </td>
                      </tr>
                    );
                  }

                  // ── Return / debit note ───────────────────────────────
                  const ret = r.ret;
                  const rprod = (products || []).find(pr => pr.id === ret.product_id);
                  return (
                    <tr key={key} className="hover:[&>td]:bg-tile [&>td]:transition-colors [&>td]:duration-(--dur-press)">
                      <td className={cn(td, 'whitespace-nowrap tabular-nums')}>{shortDay(r.date)}</td>
                      <td className={td}><Pill tone="info">Return</Pill></td>
                      <td className={td}>
                        <span className="font-tight text-[13.5px] font-semibold tabular-nums">{ref8(ret.id)}</span>
                        <small className="block max-w-[320px] truncate text-[12px] text-mute">
                          {rprod?.name || ret.product_name || 'Debit note'}
                          {ret.quantity ? ` · ${Number(ret.quantity)} units` : ''}
                          {ret.reason ? ` · ${ret.reason}` : ''}
                        </small>
                      </td>
                      <td className={cn(td, 'text-right text-faint')} />
                      <td className={cn(td, 'text-right font-tight tabular-nums whitespace-nowrap text-info-text')}>{amountWords(r.credit)}</td>
                      {bal}
                      <td className={cn(td, 'no-print')} />
                    </tr>
                  );
                })}
                {/* Newest-first puts the oldest line last, so the carried
                    balance belongs at the foot of the list, not the head. */}
                {hiddenBefore > 0 && newestFirst && displayRows.length > 0 && broughtForward}
              </tbody>
              {ledgerRows.length > 0 && paymentFilter === 'ALL' && !searchTerm.trim() && (
                <tfoot>
                  <tr className="font-tight text-[13.5px] font-semibold tabular-nums">
                    <td colSpan="3" className="border-t border-line px-2.5 py-3 pl-4">
                      Closing balance
                      <span className="ml-2 font-sans text-[12.5px] font-medium text-body">
                        {hiddenBefore > 0 ? `billed and paid cover ${shortDay(rangeStart)} onwards · ` : ''}{filteredRows.length} {filteredRows.length === 1 ? 'row' : 'rows'}
                      </span>
                    </td>
                    <td className="border-t border-line px-2.5 py-3 text-right">{money(ledgerTotals.debit, cur)}</td>
                    <td className="border-t border-line px-2.5 py-3 text-right">{money(ledgerTotals.credit, cur)}</td>
                    <td className={cn('border-t border-line px-2.5 py-3 text-right', closing > 0.01 ? 'text-bad-text' : 'text-good-text')}>{money(closing, cur)}</td>
                    <td className="no-print border-t border-line" />
                  </tr>
                  {/* Unpaid credit bills alone can add up to more than the
                      closing balance: the ledger also credits debit notes and
                      on-account money. Say why. */}
                  {Math.abs(closing - metrics.billsDue) > 0.01 && (
                    <tr>
                      <td colSpan="7" className="px-3.5 pb-3 text-right text-[12px] text-body">
                        Unpaid credit bills add up to {rupees(metrics.billsDue, cur)}
                        {metrics.totalReturns > 0.01 && <> · less {rupees(metrics.totalReturns, cur)} in credit notes</>}
                        {onAccountPayments.length > 0 && <> · less {rupees(onAccountTotal, cur)} paid on account</>}
                      </td>
                    </tr>
                  )}
                </tfoot>
              )}
              {!(ledgerRows.length > 0 && paymentFilter === 'ALL' && !searchTerm.trim()) && filteredRows.length > 0 && (
                <tfoot>
                  <tr><td colSpan="7" className="border-t border-line px-4 py-2.5 text-[12.5px] text-body">{filteredRows.length} {filteredRows.length === 1 ? 'row' : 'rows'} · clear the filter and search to see the closing balance</td></tr>
                </tfoot>
              )}
            </table>
          </div>
        </div>

        <div className={cn('mt-4 grid gap-4', openCredit > 0.01 ? 'lg:grid-cols-[minmax(0,1fr)_minmax(0,1.5fr)]' : '')}>
          {/* Credit notes: money the supplier owes back. Not netted off Amount
              due on purpose -- whether it offsets the next bill or comes back
              as cash is the shopkeeper's call. Applied only when told to. */}
          {openCredit > 0.01 && (
            <div className="m-rise rounded-[14px] border border-line bg-surface px-4 py-3.5" style={{ '--i': 3 }}>
              <Eyebrow>Credit notes</Eyebrow>
              <div className="mt-1 font-tight text-[22px] font-semibold tracking-[-0.02em] tabular-nums text-info-text">{money(openCredit, cur)}</div>
              <span className="text-[12px] text-mute">Owed to you, not yet used</span>
              {creditNotes.filter(c => c.open > 0.01).map(c => (
                <div key={c.id} className="mt-2 flex items-center gap-2.5 rounded-[10px] bg-info-soft py-[9px] pl-3 pr-2.5">
                  <div className="min-w-0">
                    <b className="block truncate font-tight text-[13px] font-semibold">{c.product_name || 'Return'}</b>
                    <small className="block text-[11.5px] tabular-nums text-body">
                      {shortDay(c.date)} · #{(c.id || '').slice(-6).toUpperCase()}
                      {c.used > 0.01 && <> · {rupees(c.used, cur)} already applied</>}
                    </small>
                  </div>
                  <span className="ml-auto font-tight font-semibold tabular-nums text-info-text">{num2(c.open)}</span>
                  {metrics.payable > 0.01 && canPay && (
                    <Button size="xs" variant="dark" className="no-print" title="Apply this credit against the supplier's open bills"
                      onClick={() => runOffset(c.id)} disabled={offsetting === c.id}>
                      {offsetting === c.id ? '…' : 'Offset'}
                    </Button>
                  )}
                </div>
              ))}
              {metrics.payable <= 0.01
                ? <p className="mt-2 text-[12px] text-mute">Nothing outstanding to offset against — collect this as cash or hold it for the next bill.</p>
                : <p className="mt-2 text-[12px] text-mute">Offset uses it against the open bills. It is not taken off Amount due until you do.</p>}
              {offsetMsg && (
                <p className={cn('mt-2 text-[12px] font-semibold', offsetMsg.ok ? 'text-good-text' : 'text-bad-text')} role={offsetMsg.ok ? 'status' : 'alert'}>{offsetMsg.text}</p>
              )}
            </div>
          )}

          <div className="m-rise rounded-[14px] border border-line bg-surface px-4 py-3.5" style={{ '--i': 3 }}>
            <h4 className="mb-2 flex items-center gap-2 font-tight text-[14px] font-semibold">Purchases<span className="ml-auto text-[12px] font-medium text-mute">All time</span></h4>
            <div className={cn('grid gap-2', openCredit > 0.01 ? 'grid-cols-3' : 'grid-cols-3 lg:grid-cols-6')}>
              {[
                ['Average purchase', rupees(metrics.avg, cur), ''],
                ['Last purchase', metrics.last ? formatDate(metrics.last) : 'N/A', ''],
                ['Cash paid', rupees(metrics.cashPaid, cur), 'text-good-text'],
                ['Credit purchases', rupees(metrics.creditTotal, cur), ''],
                ...(metrics.totalReturns > 0 ? [
                  ['Returns', `−${rupees(metrics.totalReturns, cur)}`, 'text-bad-text'],
                  ['Net purchased', rupees(metrics.net, cur), ''],
                ] : []),
              ].map(([label, val, cls]) => (
                <div key={label} className="rounded-[10px] bg-tile px-3 py-[9px]">
                  <span className="text-[12px] text-body">{label}</span>
                  <b className={cn('mt-0.5 block font-tight text-[15px] font-semibold tabular-nums', cls)}>{val}</b>
                </div>
              ))}
            </div>
          </div>
        </div>
      </div>

      <PaySupplierDialog open={payOpen} onClose={() => { setPayOpen(false); setPayTarget(null); }}
        supplierId={supplier?.id || payTarget?.supplier_id || id} supplierName={supplier.name}
        target={payLine || payTarget} follows={payFollows} bill={payTargetBill || (payTarget ? billById.get(payTarget.id) : null)}
        lineName={payTarget ? lineName(payTarget) : ''}
        owed={answer === 'answered' ? { label: 'Amount due', amount: metrics.payable } : null} prefill={payPrefill}
        cur={cur} paySupplier={payThem} payPurchase={payOnLine} onRecheck={payTarget ? () => checkPaid() : () => recheck(supplier.id)}
        onSettled={() => {
          setPayOpen(false); setPayTarget(null);
          const whole = !payTargetBill || payTargetBill.due <= 0.005;
          addNotification(`${whole ? 'Bill' : 'This line of bill'} ${billRef(payTargetBill || payTarget)} is paid in full now.`, 'info');
        }}
        hold={payLine && isHeld([payLine])
          ? onTheWay([payLine]) ? { held: true, recheck: false, reason: 'Another payment here is still on its way. The bill can be paid once it is answered.' }
          : { held: true, recheck: !payReading, reason: payReading ? 'The last payment on this bill had no plain yes. The bill is being read again first.' : 'The bill could not be read again after its last payment. Paying waits until it is.' }
          : payHold({ moneyHold, answer, gone: payTarget && !payLine && 'This bill line', waiting: payTarget ? waitsOn.get(payTarget.id) : waits,
            left: payLine ? dueOf(payLine) - (waitsOn.get(payLine.id) || 0) : metrics.payable,
            refused: refusedHold(waitingHere, { supplierId: supplier.id, purchaseIds: payTarget ? [payTarget.id] : null }, supplier.name) })}
        waiting={payTarget ? waitsOn.get(payTarget.id) : waits}
        onPaid={({ amount, queued }) => addNotification(queued
          ? `Payment of ${rupees(amount, cur)} saved on this computer; it will sync when you are online.`
          : `Paid ${rupees(amount, cur)} to ${supplier.name}.`, 'success')}
        onLateFailure={({ amount, text }) => addNotification(`Payment of ${rupees(amount, cur)} to ${supplier.name}: ${text}`, 'error', 0)} />

      <EditPaymentDialog open={!!editTarget} target={editTarget} onClose={() => setEditTarget(null)} cur={cur}
        editSupplierPayment={said((_id, { amount }) => `Change of a payment to ${supplier.name}, now ${rupees(amount, cur)}`, editSupplierPayment)} hold={moneyHold}
        onSaved={(n) => addNotification(`Payment changed to ${rupees(n, cur)}.`, 'success')} />

      <DeletePaymentDialog open={!!deleteTarget} target={deleteTarget} onClose={() => setDeleteTarget(null)} cur={cur}
        supplierName={supplier.name} hold={moneyHold}
        deleteSupplierPayment={said(() => `Delete the payment of ${rupees(deleteTarget?.amount, cur)} to ${supplier.name}`, deleteSupplierPayment)}
        onDeleted={(t) => addNotification(`Payment of ${rupees(t.amount, cur)} deleted.`, 'success')} />

      <DeletePurchaseDialog target={deleteBill} cur={cur} owed={closing} productName={lineName}
        payments={supplierPayments} returns={purchaseReturns}
        canEdit={canPay} hold={moneyHold}
        offline={isElectron() && typeof navigator !== 'undefined' && navigator.onLine === false}
        deletePurchase={said(() => `Delete bill ${billRef(deleteBill?.bill)} of ${supplier.name}`, removePurchase)}
        onClose={() => setDeleteBill(null)}
        onReread={async () => { await refetch?.(); }}
        onDone={(t, res, f) => {
          setDeleteBill(null);
          addNotification(res?.data?.already_deleted ? 'That bill was already deleted.'
            : `Bill ${billRef(t.bill)} deleted.${f.products ? ' Its stock was taken back out.' : ''}`, 'success');
        }} />
    </div>
  );
};

/**
 * Another supplier in the address (the header search, the browser's Back) is another page:
 * an open pay, edit or delete dialog and what was typed in it stay with the supplier they
 * were opened for, and are never sent for the one shown now.
 */
export default function SupplierLedgerPage() {
  const { id } = useParams();
  return <SupplierLedger key={id} />;
}
