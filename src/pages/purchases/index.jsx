import React, { useRef, useState, useMemo, useEffect } from 'react';
import { useSearchParams, useLocation, useNavigate } from 'react-router-dom';
import { useAuth } from '../../context/AuthContext';
import { useTenant } from '../../context/TenantContext';
import { useNotifications } from '../../context/NotificationContext';
import { usePurchases } from '../../hooks/usePurchases';
import { useAccounts, accountForMethod } from '../../hooks/useAccounts';
import { useInventory } from '../../hooks/useInventory';
import { useLater } from '../../hooks/useLater';
import Dialog from '../../components/ui/Dialog';
import { Tabs } from '../../components/ui/Tabs';
import { Button } from '../../components/ui/button';
import { PageSkeleton } from '../../components/ui/States';
import { formatCurrency, generateRef, todayISOInAppTZ } from '../../lib/utils';
import { dateProblem } from '../../lib/billDate';
import { groupPurchasesIntoBills, dueOf as billDueOf, isCreditType } from '../../lib/bills';
import { billNoAll, billNoShort } from '../../lib/billNumbers';
import { buildVoucherModel, voucherNo } from './lib/voucher';
import { decorateBills, lineDeltas, allocatePayment, fmtDate, setBillStatus, markUnsent, NOT_SENT } from './lib/register';
import { monthSummary, monthEnd } from './lib/monthSummary';
import { useGstr3bInward } from '../../components/reports/useGstr3bOutward';
import GstReminderBills from './components/GstReminderBills';
import { gstFieldsShown } from '../../lib/purchaseGstBill';
import { withTimeLimit } from '../../lib/writeOutcome';
import { classifyWrite } from '../../lib/serverReach';
import { billEditPaymentSlices, billPaymentFailure, linesBeforePay } from './lib/billEditPayment';
import { arrivedLines, billPayloads, joinBill, joinFirstBill, leftDuplicate, ownBill, payRest, restOfPaidNow, saveLine } from './lib/saveBill';
import { usePayCheck } from '../../hooks/usePayCheck';
import { refusedHold, asIfSent, waitingByLine, withWaiting } from '../../lib/waitingSupplierPayments';
import { WaitingPayments } from '../../components/suppliers/WaitingPayments';
import { beingRead, noticeOf, supplierKey } from '../../lib/billPaymentNotes';
import { useOpenedLines, useReadBeforePay } from '../../hooks/useOpenedLines';
import { useSupplierPayCheck } from '../../hooks/useSupplierPayCheck';
import { ON_THE_WAY } from '../../lib/paymentOnTheWay';
import { differs, paidOnServer, sumPaid } from '../../lib/paidOnServer';
import { dialogOpen } from '../../hooks/useCoversPage';
import { voucherHtml } from './lib/voucherHtml';
import PurchaseForm from './components/PurchaseForm';
import BillEditForm from './components/BillEditForm';
import BillFormWaits from './components/BillFormWaits';
import BillPaymentsModal from './components/BillPaymentsModal';
import MultiPurchaseForm from './components/MultiPurchaseForm';
import PurchaseReturnForm from './components/PurchaseReturnForm';
import PriceHistory from './components/PriceHistory';
import BillRegister from './components/BillRegister';
import BillDetailPanel from './components/BillDetailPanel';
import PayBillsDialog from './components/PayBillsDialog';
import DeletePurchaseDialog from '../../components/suppliers/DeletePurchaseDialog';
import { isElectron } from '../../lib/offline/hookAdapter';
import { NO_HOLD } from '../../lib/moneyGate';

// The bill panel's buttons stay within reach of Tab behind an open pay dialog: none of them acts then.
const NONE_WAITING = [];
const NOT_WHILE_PAYING = Object.fromEntries(['onPay', 'onPayments', 'onEdit', 'onHistory', 'onDuplicate', 'onReturn', 'onDelete'].map((k) => [k, () => {}]));

const PurchasesPage = () => {
  const { currentTenantId, businessProfile, reloadBusinessProfile } = useTenant();
  // Kept for editPurchaseBill, which resolves the account for a part payment.
  const { accounts: payAccounts = [] } = useAccounts(currentTenantId);
  const { currentUser, hasPermission } = useAuth();
  const location = useLocation();
  const navigate = useNavigate();
  const { addNotification, removeNotification } = useNotifications();
  const { purchases, purchaseReturns, suppliers, add: addPurchase, editPurchaseBill, supplierPayments, editSupplierPayment, deleteSupplierPayment, updateStatus: updatePurchaseStatus, remove: removePurchase, addReturn, payPurchase, loading: purLoading, taxColumns, billGst, askGst, setSupplierGstin, refetch: refetchPurchases, moneyHold: purHold = NO_HOLD, unsent, waitingPayments = NONE_WAITING, takeBackPayment } = usePurchases(currentTenantId, { withWaiting: true });
  const { products, inventoryLocations, loading: prodLoading, addProduct, setSellingPrice } = useInventory(currentTenantId);
  const warehouses = (inventoryLocations || []).filter(l => l.type === 'WAREHOUSE');

  const [activeTab, setActiveTab] = useState('purchases'); // 'purchases' | 'returns'
  const [showAddModal, setShowAddModal] = useState(false);
  // Closes the form a moment after "Saved". Closed by hand before that, it must
  // not close the next one that is opened.
  const [later, cancelLater] = useLater();
  // Which opening of the form this is. A slow answer belongs to the one it was
  // sent from: it never closes the next, where someone is typing.
  const formNo = useRef(0);
  const restPayIds = useRef(new Map());   // see payRest
  useEffect(() => {
    if (!showAddModal) return undefined;
    return () => { formNo.current += 1; cancelLater(); };
  }, [showAddModal, cancelLater]);
  // Inventory side panel "Reorder" lands here as ?reorder=<productId>: open the
  // new-purchase form with that product on its first line, then drop the param.
  const [searchParams, setSearchParams] = useSearchParams();
  const [reorderId, setReorderId] = useState(null);
  // The Dashboard's "Add purchase" lands here as ?new=1: open the form empty.
  useEffect(() => {
    if (searchParams.get('new') !== '1') return;
    setShowAddModal(true);
    const next = new URLSearchParams(searchParams);
    next.delete('new');
    setSearchParams(next, { replace: true });
  }, [searchParams, setSearchParams]);
  useEffect(() => {
    const id = searchParams.get('reorder');
    if (!id) return;
    setReorderId(id);
    setShowAddModal(true);
    const next = new URLSearchParams(searchParams);
    next.delete('reorder');
    setSearchParams(next, { replace: true });
  }, [searchParams, setSearchParams]);
  const wasOpen = React.useRef(false);
  useEffect(() => {
    if (wasOpen.current && !showAddModal) setReorderId(null);
    wasOpen.current = showAddModal;
  }, [showAddModal]);
  const [editBillTarget, setEditBillTarget] = useState(null); // whole bill being edited
  const [billSaving, setBillSaving] = useState(false);
  const [paymentsTarget, setPaymentsTarget] = useState(null); // bill whose payments are open
  const [returnTarget, setReturnTarget] = useState(null); // purchase being returned
  const [returnLoading, setReturnLoading] = useState(false);
  const [addLoading, setAddLoading] = useState(false);

  // ── Pay / Duplicate / Print targets ─────────────────────────────────────────
  const [payTarget, setPayTarget] = useState(null);
  const [payAmount, setPayAmount] = useState('');
  const [payTyped, setPayTyped] = useState(false);   // the amount is not the one the dialog filled in
  const [payMethod, setPayMethod] = useState('CASH');
  const [payDate, setPayDate]     = useState(() => todayISOInAppTZ());
  const [paySubmitting, setPaySubmitting] = useState(false);
  // Which opening of the pay dialog this is: a payment still being checked belongs to its own.
  const payNo = useRef(0);
  const [payLooking, setPayLooking] = useState(false);   // nothing is sent yet: Cancel still works
  // A payment has gone out and is not answered yet: its dialog stays as it is, with its button off.
  const paySent = useRef(false);
  const [dupTarget, setDupTarget]   = useState(null); // purchase to duplicate (prefill single form)
  const [dupSent, setDupSent]       = useState(null); // { payload, notice }, while the server has not answered clearly
  const dupNo = useRef(0);          // which Duplicate dialog: an answer can come after it was closed
  const dupSaving = useRef(false);
  const [detailId, setDetailId] = useState(null); // bill open in the side panel
  const [historyProduct, setHistoryProduct] = useState(null); // product whose price history is open
  // Credit terms, paid and due all come from src/lib/bills.js so this screen and
  // the supplier ledger cannot disagree about what is owed.
  const _credit = isCreditType;
  const dueOf = billDueOf;

  // Header summary — this-month spend and claimable ITC (lib/monthSummary).
  // "This month" is the shop's month (todayISOInAppTZ), not the UTC one.
  // ITC is the GSTR-3B report's own figure for the month (get_gstr3b_inward),
  // re-read whenever the purchases change.
  const monthToday = todayISOInAppTZ();
  const { inward: monthInward, refetch: refetchMonthInward } = useGstr3bInward(
    `${monthToday.slice(0, 7)}-01`, monthEnd(monthToday.slice(0, 7)));
  const monthInwardSeen = React.useRef(false);
  useEffect(() => {
    if (!monthInwardSeen.current) { monthInwardSeen.current = true; return; }
    refetchMonthInward();
  }, [purchases, refetchMonthInward]);
  const summary = useMemo(() => monthSummary({
    purchases, dueOf, today: monthToday, inward: monthInward,
  }), [purchases, dueOf, monthToday, monthInward]);


  const productNameById = useMemo(() => {
    const m = {};
    (products || []).forEach(x => { m[x.id] = x.name || ''; });
    return m;
  }, [products]);

  // The voucher needs the whole product, not just its name — hsn_code, unit and
  // taxRate all appear on the printed document.
  const productById = useMemo(() => {
    const m = {};
    (products || []).forEach(x => { m[x.id] = x; });
    return m;
  }, [products]);

  // Every bill, from the one definition of a bill (src/lib/bills.js), then
  // given what the register needs: due date, state, price movement per line,
  // and how it was paid. The register filters and totals whole bills, so a
  // part-matching bill never loses lines before it is added up.
  const today = todayISOInAppTZ();
  const allBills = useMemo(() => groupPurchasesIntoBills(purchases || []), [purchases]);
  const deltas = useMemo(() => lineDeltas(purchases || []), [purchases]);
  const waitsOn = useMemo(() => waitingByLine(purchases || [], waitingPayments, supplierPayments), [purchases, waitingPayments, supplierPayments]);
  const registerBills = useMemo(() => markUnsent(withWaiting(decorateBills(allBills, {
    suppliers: suppliers || [],
    payments: supplierPayments || [],
    deltas,
    productById,
    homeStateCode: String(businessProfile?.gst_no || '').slice(0, 2),
    today,
  }), waitsOn, waitingPayments), unsent), [waitsOn, waitingPayments, allBills, suppliers, supplierPayments, deltas, productById, businessProfile, today, unsent]);

  // Professional, self-contained printable purchase voucher (own CSS — the
  // print window has none of the app's styles).
  // Print the whole bill, not one row of it.
  //
  // This used to take a single `purchases` row, so a two-product bill printed
  // as two half-vouchers that each showed part of the money and neither of
  // which added up to what the supplier was handed.
  //
  // The model and the document live in ./lib/voucher and ./lib/voucherHtml so
  // the arithmetic -- tax split, totals, amount in words -- is unit tested
  // rather than trusted because it looked right on screen once.
  const printVoucher = (bill) => {
    if (!bill) return;
    const model = buildVoucherModel({
      bill,
      supplier: {
        ...(suppliers || []).find(s => s.id === bill.supplier_id),
        name: (suppliers || []).find(s => s.id === bill.supplier_id)?.name || bill.supplier_name,
        __homeStateCode: String(businessProfile?.gst_no || '').slice(0, 2),
      },
      productById,
    });
    const w = window.open('', '_blank');
    if (!w) { addNotification('Allow pop-ups to print the voucher', 'error'); return; }
    w.document.write(voucherHtml(model, businessProfile || {}));
    w.document.close();
  };

  // Pay one bill, or several of one supplier's bills from the register's bulk
  // bar. The money is spread oldest bill first, and within a bill oldest line
  // first, never past what a line owes; each slice is recorded against its own
  // purchase row by settle_purchase_payment, so balances move on the server.
  // One that is still in this computer's queue is never among them (lib/register markUnsent).
  const openPay = (bills) => {
    if (paySent.current) return;
    const list = bills.filter((b) => !b.notSent).sort((a, b) => String(a.date).localeCompare(String(b.date)));
    if (!list.length) return;
    const total = list.reduce((s2, b) => s2 + b.total, 0);
    const paid = list.reduce((s2, b) => s2 + b.paid, 0);
    const waiting = list.reduce((s2, b) => s2 + (b.waitingPay || 0), 0);   // already paid from here, and not sent yet
    payNo.current += 1;
    setPaySubmitting(false); setPayLooking(false);
    setPayTarget({
      id: list[0].id,
      bills: list,
      lines: list.flatMap(b => b.lines),
      opened: list.flatMap(b => b.lines),   // as they were when the person opened it
      supplier_id: list[0].supplier_id,
      supplier_name: list[0].supplier_name,
      total_amount: total,
      paid_amount: paid,
      waiting,
    });
    setPayAmount((Math.round((total - paid - waiting) * 100) / 100).toFixed(2)); setPayTyped(false);
    setPayMethod('CASH');
    setPayDate(todayISOInAppTZ());
  };

  // Cancelled, also while an earlier payment is being looked up: this one is not sent any more.
  const cancelPay = () => { if (paySent.current) return; payNo.current += 1; setPaySubmitting(false); setPayLooking(false); setPayTarget(null); };

  // After a payment without a plain yes its bill is read again before it is paid again.
  const { lineAfter, payLine, hold: holdBills, onTheWay, checkPaid, askLost, isHeld, reading: payReading } = usePayCheck({
    tenantId: currentTenantId, purchases, bills: registerBills, payPurchase, refetch: refetchPurchases, notify: addNotification, unnotify: removeNotification,
    // A dialog opened meanwhile holds the figures from before: start it again.
    onRead: (ids) => {
      if (!payTarget?.bills.some((b) => b.lines.some((l) => ids.includes(l.id)))) return;
      const now = registerBills.filter((b) => payTarget.bills.some((x) => x.id === b.id) && b.due > 0.005);
      if (now.length) openPay(now); else setPayTarget(null);
    },
  });
  // A payment of Edit bill or "Paid now" failed on this line. Without an answer the words say that the bill is
  // being read again: they go once it is read, or that payment is settled.
  const sayPayFailed = (f, line, sentAs, bill) => {
    const shown = addNotification(f.text, 'error', 0);
    if (f.maySaved && sentAs) noticeOf(currentTenantId, { ...lineAfter(bill), about: beingRead(line), lines: [line], ids: [sentAs], takeAway: () => removeNotification?.(shown) });
  };
  // Opened with "look at what is paid" on the screen: its figures follow the read that this starts, and that one only.
  // Any other dialog stays as it was opened. A typed amount is still for what was paid then (submitPay).
  const payFollows = useReadBeforePay({
    tenantId: currentTenantId, opened: payTarget?.id, readAgain: refetchPurchases,
    about: payTarget ? [...payTarget.lines.map((l) => l.id), supplierKey(payTarget.supplier_id)] : [],
  });
  useEffect(() => {
    if (!payFollows || !payTarget || paySubmitting) return;
    const now = payTarget.bills.map((b) => registerBills.find((x) => x.id === b.id)).filter(Boolean);
    if (!now.length || !differs(sumPaid(now.flatMap((b) => b.lines)), sumPaid(payTarget.lines))) return;
    const owing = now.filter((b) => b.due > 0.005);
    if (!owing.length) {
      cancelPay();
      const names = now.map((b) => billNoShort(b) || voucherNo(b));
      addNotification(`${names.length > 1 ? 'Bills' : 'Bill'} ${names.join(', ')} ${names.length > 1 ? 'are' : 'is'} paid in full now.`, 'info');
      return;
    }
    const kept = { payMethod, payDate };
    openPay(owing);
    setPayTarget((t) => t && { ...t, opened: payTarget.opened });
    if (payTyped) { setPayAmount(payAmount); setPayTyped(true); }
    setPayMethod(kept.payMethod); setPayDate(kept.payDate);
  // eslint-disable-next-line react-hooks/exhaustive-deps -- when the list changes
  }, [payFollows, registerBills, paySubmitting]);
  const payHeld = !!payTarget && isHeld(payTarget.lines);
  // So is an earlier payment to the whole supplier, made on their page: it paid bills on this list.
  const { ask: askWhole } = useSupplierPayCheck({
    tenantId: currentTenantId, supplierPayments, paySupplier: null, refetch: refetchPurchases, notify: addNotification,
    nameOf: (sid) => suppliers.find((x) => x.id === sid)?.name || 'this supplier',
    onShown: (ids) => { if (ids.includes(payTarget?.supplier_id)) cancelPay(); },
  });
  const payWaits = !!payTarget && onTheWay(payTarget.lines);
  // A refused payment that is still in this computer's queue: nothing else is paid there until it is settled.
  const refusedOn = (b) => (b ? refusedHold(waitingPayments, { supplierId: b.supplier_id, purchaseIds: (b.lines || [b]).map((l) => l.id) }, b.supplier_name || 'this supplier') : null);
  const payRefused = refusedOn(payTarget);

  const submitPay = async () => {
    if (!payTarget || payHeld || payRefused) return;
    const amt = Number(payAmount);
    if (!(amt > 0)) { addNotification('Enter a valid amount', 'error'); return; }
    const badDate = dateProblem(payDate, { what: 'payment' });
    if (badDate) { addNotification(badDate, 'error'); return; }
    const due = dueOf(payTarget) - (payTarget.waiting || 0);
    if (amt > due + 0.005) { addNotification(`That is more than the ${formatCurrency(due)} due`, 'error'); return; }
    // Confirm before paying a supplier — blocks the thread so a double-tap can't
    // fire two payments.
    if (!window.confirm(`Pay ${formatCurrency(amt)} to ${payTarget.supplier_name || 'supplier'} (${payMethod})?`)) return;
    setPaySubmitting(true);
    const slices = allocatePayment(asIfSent(payTarget.lines || [payTarget], waitsOn), amt);
    const planned = Math.round(slices.reduce((s2, x) => s2 + x.amount, 0) * 100) / 100;
    if (Math.abs(planned - amt) > 0.005) {
      setPaySubmitting(false);
      addNotification(`Only ${formatCurrency(planned)} of ${formatCurrency(amt)} can be placed against these bills. Nothing was recorded.`, 'error');
      return;
    }
    const no = payNo.current;
    const held = await holdBills(payTarget.lines, payTarget.supplier_id);
    if (!held) {
      setPaySubmitting(false);
      addNotification(`Nothing was sent: ${ON_THE_WAY}.`, 'error');
      return;
    }
    setPayLooking(true);
    const theirs = await askWhole(payTarget.supplier_id, { amount: amt, still: () => payNo.current === no });
    if (theirs.say === 'gone') { held.letGo(); return; }
    setPayLooking(false);
    if (theirs.say !== 'go') { held.letGo(); setPaySubmitting(false); addNotification(theirs.words, 'error'); return; }
    const answer = await askLost(payTarget.lines, { amount: amt, still: () => payNo.current === no, slices: slices.map((x) => ({ ...x, method: payMethod, date: payDate })) });
    if (answer !== 'go') held.letGo();
    if (answer === 'gone') return;
    if (answer !== 'go') {
      setPaySubmitting(false);
      if (answer === 'stop') addNotification('Nothing was sent: an earlier payment here had no plain yes, and what is paid has changed or could not be read. Look at the bill again first.', 'error');
      return;
    }
    // Changed since the dialog was opened (Edit bill, another tab, another device): its figures are old.
    const seen = payTyped ? payTarget.opened : payTarget.lines;
    const paidThen = sumPaid(seen);
    const now = await paidOnServer(seen);
    const paidIs = now ? sumPaid(now) : paidThen;
    if (payNo.current !== no) { held.letGo(); return; }
    if (differs(paidIs, paidThen)) {
      held.letGo();
      cancelPay();
      refetchPurchases?.();
      addNotification(`Nothing was sent: ${formatCurrency(paidIs)} is paid here now. It was ${formatCurrency(paidThen)} when you opened this. Look at what is still due, then pay again.`, 'error', 0);
      return;
    }
    let done = 0;
    let queued = false;
    let failure = null;
    let failedAs = null;
    let failedLine = null;
    paySent.current = true;
    try {
      for (const sl of slices) {
        const { error, sentAs, queued: kept } = await payLine({ by: held.by, supplierId: payTarget.supplier_id, purchaseId: sl.purchaseId, amount: sl.amount, method: payMethod, date: payDate });
        if (error) { failure = error; failedAs = sentAs; failedLine = sl.purchaseId; break; }
        done += sl.amount;
        queued = queued || !!kept;
      }
    } finally { held.letGo(); paySent.current = false; setPaySubmitting(false); }
    // The Cash/Bank posting is NOT done here any more.
    // trg_supplier_payments_post_ledger writes it from the payment row itself,
    // which covers every path that records one -- this button, the supplier
    // ledger, the bulk FIFO settle, offline replay and mobile. Posting here as
    // well would book the same money out twice. (Only 11 of 34 payments ever
    // reached an account, precisely because this was the one path that did it.)
    if (failure) {
      // Never swallowed: say what went through and what did not. A dropped
      // connection may still have recorded the last slice, so it is not
      // reported as unsaved.
      console.error('[purchases] payment failed after', done, failure);
      const outcome = classifyWrite(failure, { noun: 'payment' });
      const head = done > 0 ? `${formatCurrency(done)} of ${formatCurrency(amt)} was recorded. ` : '';
      const shown = addNotification(outcome.maySaved
        ? `${head}${outcome.title}. It may have been recorded: check the bill's payments before paying again. (${outcome.detail})`
        : `${head}${outcome.title}: ${outcome.detail}`, 'error', outcome.maySaved ? 0 : undefined);
      if (outcome.maySaved && failedAs) noticeOf(currentTenantId, { ...lineAfter(payTarget.bills.find((b) => b.lines.some((l) => l.id === failedLine))), ids: [failedAs], takeAway: () => removeNotification(shown) });   // until that payment is settled
      // The dialog's lines and due are now stale; close it so a retry starts
      // from the bills as they stand.
      setPayTarget(null); setPayAmount('');
      checkPaid();
      return;
    }
    addNotification(queued ? `Payment of ${formatCurrency(amt)} saved on this computer; it will sync when you are online.` : `Payment of ${formatCurrency(amt)} recorded`, 'success');
    setPayTarget(null); setPayAmount('');
    checkPaid();   // one of them may have been found by looking it up
  };

  // The WAC helper that used to live here is gone, and must not come back.
  //
  // It blended the new line's rate into the product's previous cost, weighted
  // by the stock figure in the React copy of that product -- a row already one
  // purchase out of date -- and wrote the result immediately after
  // addPurchase. process_purchase had just set that same column from the
  // actual open batches, so the client's answer landed on top of the
  // database's and won.
  //
  // Two writers, two definitions of "cost", last one wins. That is how the
  // item screen came to show Rs 5.50 for stock that cost Rs 7.82, and a
  // 35.3 % margin on units being sold at a Rs 0.50 loss.
  //
  // recompute_product_cost is now the only writer, and consume_fifo calls it
  // too, so the figure tracks the shelf rather than only tracking purchases.

  // ── Quick-create product from barcode ──────────────────────────────────────
  const handleCreateProduct = async (productData) => {
    const { data, error } = await addProduct(productData);
    if (error) { alert('Failed to create product: ' + error.message); return null; }
    return data;
  };

  // ── Multi-item purchase save ─────────────────────────────────────────────────
  // items: the lines to save now. One with `again` is a payload that had no
  // clear answer; it goes out as it was. kept: what this bill's earlier Save
  // left saved or unanswered; waiting: those of them that went into this computer's
  // queue. The result says it line by line, by item.key; arrived: the ids of
  // `waiting` that the server has by now; paid: what was recorded of "Paid now"
  // on lines already saved.
  const handleSaveMultiPurchase = async ({ header, items, kept = [], waiting = [], priceUpdates = [] }) => {
    setAddLoading(true);
    const mine = formNo.current;
    const supplierName = suppliers.find(s => s.id === header.supplier_id)?.name || '';
    const { supabase } = await import('../../lib/supabase');
    let failed = 0;
    let unsure = 0;     // no answer, or only the gateway's: may have saved
    let firstError = '';
    const expiryMissed = [];
    const results = [];

    const fresh = billPayloads({
      header, items: items.filter((i) => !i.again), kept,
      base: { supplier_name: supplierName, userId: currentUser?.id }, newId: () => generateRef('PUR'),
    });

    for (const item of items) {
      const payload = item.again || fresh.shift();
      const { state, error, queued } = await saveLine(payload, { add: addPurchase, client: supabase });
      results.push({ key: item.key, state, payload, queued: !!queued });
      if (queued && item.expiry_date) expiryMissed.push(`${productNameById[item.linked_product_id] || item.linked_product_id} (${fmtDate(item.expiry_date)})`);
      if (state !== 'saved') {
        // Surface the real reason — swallowing it turned a hard DB error
        // ("function is not unique") into a bare "N item(s) failed to save".
        console.error('[purchase] save failed for', item.linked_product_id, error);
        if (!firstError) firstError = error?.message || String(error);
        failed++;
        if (state === 'unsure') unsure++;
        continue;
      }
      // Expiry: process_purchase has already created this line's batch. Stamp
      // the expiry on THAT batch. This used to insert a second batch for the
      // same stock -- 13 purchases at one shop held 134 units in batches for
      // 67 bought, which skews FIFO cost and the average cost.
      if (item.expiry_date && !queued) {
        // Time-limited: a supabase-js call can wait on the auth session with
        // no fetch started, so nothing else bounds it (see usePurchases.add).
        const { error: expErr, count } = await withTimeLimit(supabase.from('product_batches')
          .update({ expiry_date: item.expiry_date }, { count: 'exact' })
          .eq('purchase_id', payload.id).eq('tenant_id', currentTenantId))
          .catch((err) => ({ error: err, count: 0 }));
        if (expErr || !count) {
          console.error('[purchase] expiry not recorded for', payload.id, expErr);
          expiryMissed.push(`${productNameById[item.linked_product_id] || item.linked_product_id} (${fmtDate(item.expiry_date)})`);
        }
      }
    }
    const arrived = await arrivedLines(supabase, waiting);
    // Every item of the bill that is only here, also from an earlier Save.
    const here = [...waiting.filter((p) => !arrived.includes(p.id)), ...results.filter((r) => r.queued).map((r) => r.payload)];
    const stillHere = here.length;
    // A line of a later Save goes on the bill the first one made.
    const savedNow = results.filter((r) => r.state === 'saved' && !r.queued).map((r) => r.payload);
    const savedBefore = kept.filter((p) => !items.some((i) => i.again === p));
    if (kept.length && savedNow.length) {
      const joinErr = await joinFirstBill([...savedBefore, ...savedNow], { client: supabase, tenantId: currentTenantId });
      if (joinErr) {
        console.error('[purchase] a line did not join its bill:', joinErr);
        addNotification(`The item is saved, but it may show on the Purchases list as a bill of its own (${joinErr.message || joinErr}).`, 'error', 0);
      }
      // The list was read before the join, and would show the line apart.
      refetchPurchases?.();
    }
    // A bill saved in parts: "Paid now" is settled once, against what was
    // really booked, when every line is in. On the server, as Edit bill does it.
    const wholeBill = [...savedBefore, ...results.map((r) => r.payload)];
    let paid = [];
    const { slices, amount, recorded } = restOfPaidNow(wholeBill, header,
      { waited: waiting.length > 0 || results.some((r) => r.queued), desktop: isElectron() });
    if (failed === 0 && kept.length && slices.length) {
      if (!recorded) {
        addNotification(`${formatCurrency(amount)} of "Paid now" is not recorded yet: ${stillHere ? 'the bill is still waiting to be sent. When it is on the server, open' : 'open'} the bill and record the payment there.`, 'error', 0);
      } else {
        let last = null;   // the payment sent last: the one that failed, if one did
        const rest = await payRest(slices, {
          payloads: wholeBill, ids: restPayIds.current, client: supabase,
          pay: async (p) => {
            const res = await payLine({ supplierId: header.supplier_id, method: 'CASH', date: header.date, ...p });
            last = { line: p.purchaseId, sentAs: res.sentAs };
            return res;
          },
        });
        paid = rest.paid;
        if (rest.error) {
          const done = Math.round(paid.reduce((t, x) => t + x.amount, 0) * 100) / 100;
          console.error('[purchase] the rest of "Paid now" failed after', done, rest.error);
          const f = billPaymentFailure(rest.error, { done, amount });
          sayPayFailed(f, last?.line, last?.sentAs, { ...header, id: last?.line, lines: slices.map((x) => ({ id: x.purchaseId })), supplier_name: suppliers.find((x) => x.id === header.supplier_id)?.name });
        }
        checkPaid();   // also when it ended well: a payment found by looking it up is not on the list
      }
    }
    // The money-OUT for a non-credit purchase is posted by the database, in
    // trg_purchases_post_ledger. It used to be posted from here, and that had
    // three holes: the try/catch swallowed a failed post, editing a bill later
    // never moved the cash with it, and only this one screen did it at all.
    // Posting from here as well would now double the money out — the same
    // mistake the supplier-payment trigger already caused once.
    // New selling prices chosen on the price-change step. Only once the whole
    // bill is in: a half-saved bill must not leave prices raised for stock
    // that never arrived.
    let priceFailed = [];
    if (failed === 0) {
      for (const u of priceUpdates) {
        // Time-limited. No answer is not a no: the price may have changed,
        // so say to check it rather than that it failed.
        const { error } = await withTimeLimit(setSellingPrice(u.productId, u.sellingPrice))
          .catch(() => ({ error: new Error('no answer within 15 seconds; it may have changed, check the item') }));
        if (error) {
          console.error('[purchase] selling price update failed for', u.productId, error);
          priceFailed.push(`${u.name}: ${error.message || String(error)}`);
        }
      }
    }
    setAddLoading(false);
    if (expiryMissed.length) {
      // Never silent: the purchase is saved, its expiry date is not.
      const many = expiryMissed.length > 1;
      addNotification(`Purchase saved, but the expiry date was not recorded for ${expiryMissed.join(', ')}. ${many ? 'These batches' : 'This batch'} will show no expiry; keep a note of the ${many ? 'dates' : 'date'}.`, 'error', 0); // stays until closed
    }
    const left = mine !== formNo.current;   // the form was closed while this was being saved
    const named = (test) => items.filter((_, n) => test(results[n]))
      .map((i) => productNameById[i.linked_product_id] || i.linked_product_id).join(', ');
    const onServer = kept.length - items.filter((i) => i.again).length + items.length - failed;
    const allHere = stillHere === savedBefore.length + results.length;
    const keptHere = `${allHere ? 'The purchase' : 'Part of the purchase'} is kept on this computer and will be sent.`;
    if (unsure > 0) {
      refetchPurchases?.();
      alert(`${unsure} item(s) could not be confirmed (${named((r) => r.state === 'unsure')}): the server did not answer, so they may have been saved.`
        + (failed > unsure ? ` ${failed - unsure} more were refused (${named((r) => r.state === 'refused')}).` : '')
        + `${firstError ? `\n\nReason: ${firstError}` : ''}`
        + (left ? '\n\nThis is the purchase you left while it was being saved. Check the Purchases list before entering it again.'
          : '\n\nPress Save again on this page: an item that was saved is not booked twice. If you leave this page, check the Purchases list before entering the bill again.')
        + (priceUpdates.length ? '\n\nSelling prices were not changed.' : ''));
    } else if (failed > 0) {
      alert(`${failed} item(s) failed to save: ${named((r) => r.state === 'refused')}.${firstError ? `\n\nReason: ${firstError}` : ''}`
        + (left ? `\n\nThis is the purchase you left while it was being saved. ${onServer > 0 ? `${onServer} item(s) of it are saved${stillHere ? `, ${stillHere} of them only on this computer until sent` : ''}. To add the others, open the bill and use Edit bill.` : 'Nothing of it is saved: enter it again.'}`
          : onServer > 0 ? `\n\n${onServer} item(s) of this bill are saved and marked "Saved"${stillHere ? ' or "Kept on this computer"' : ''}. Correct or remove the others and press Save again: the saved ones are not booked twice.` : '')
        + (priceUpdates.length ? '\n\nSelling prices were not changed.' : ''));
    } else if (priceFailed.length) {
      alert(`${stillHere ? `${keptHere} These` : 'The purchase is saved, but these'} selling prices were not updated:\n\n${priceFailed.join('\n')}`);
      if (!left) setShowAddModal(false);
    } else {
      if (priceUpdates.length) {
        addNotification?.(`Selling price updated for ${priceUpdates.length} item${priceUpdates.length > 1 ? 's' : ''}`, 'success');
      }
      // Let the Save button's "Saved" tick be seen before the dialog closes.
      if (left) addNotification(!stillHere ? 'The purchase you left is saved.'
        : allHere ? 'The purchase you left is kept on this computer and will be sent.'
          : `The purchase you left is saved, except ${here.map((p) => productNameById[p.linked_product_id] || p.linked_product_id).join(', ')}: kept on this computer and will be sent.`, 'success');
      else {
        // The button says it for less than a second: said here for as long as any message.
        // Not on the desktop app, where every purchase goes to the queue first.
        if (stillHere && !isElectron()) addNotification(keptHere, 'info');
        later(() => setShowAddModal(false), 700);
      }
    }
    return { ok: failed === 0, lines: results, arrived, paid };
  };

  const closeDuplicate = () => { dupNo.current += 1; setDupTarget(null); setDupSent(null); };
  // Closed by the person. Not confirmed yet: looked up now, or by the Save still on its way.
  const leaveDuplicate = () => {
    closeDuplicate();
    if (dupSent && !dupSaving.current) settleLeftDuplicate(dupSent);
  };
  const settleLeftDuplicate = async ({ payload, notice }) => {
    if (notice) removeNotification?.(notice);   // it asks for a Save in a dialog that is gone
    const { supabase } = await import('../../lib/supabase');
    const { there, apart } = await leftDuplicate(supabase, { id: payload.id, tenantId: currentTenantId });
    refetchPurchases?.();
    if (apart) console.error('[purchase] duplicate not given a bill of its own:', apart);
    if (there === null) addNotification('The duplicate you closed could not be looked up. It may have been saved. Check the Purchases list before you enter it again.', 'error', 0);
    else if (!there) addNotification('The duplicate you closed is not on the server yet. It may still arrive: look at the Purchases list again in a minute before you enter it again.', 'error', 0);
    else if (apart) addNotification(`The duplicate you closed was saved, but it may stand on the list as part of another bill of this supplier (${apart.message}). Its amount and stock are right. Do not duplicate it again.`, 'error', 0);
    else addNotification('The duplicate you closed was saved. It is on the Purchases list.', 'success');
  };
  // Duplicate → create a brand-new purchase from a prefilled single form.
  const handleDuplicateSave = async (data) => {
    const no = dupNo.current;
    dupSaving.current = true;
    setAddLoading(true);
    const qty = Number(data.quantity);
    const total = Number(data.total_amount);
    // A Save without a clear answer may have booked it: the next one sends the
    // same purchase with the same id, which the server cannot book twice.
    const again = dupSent;
    const payload = again?.payload || {
      id:                generateRef('PUR'),
      linked_product_id: data.linked_product_id,
      supplier_id:       data.supplier_id,
      supplier_name:     suppliers.find(s => s.id === data.supplier_id)?.name || '',
      quantity:          qty,
      unit_cost:         Number(data.unit_price) || (qty > 0 ? total / qty : 0),
      total_amount:      total,
      payment_type:      data.payment_type,
      date:              data.date,
      notes:             data.notes,
      userId:            currentUser?.id,
      locationId:        data.location_id || null,
      ownBill:           true,
    };
    const { supabase } = await import('../../lib/supabase');
    const { state, error, queued } = await saveLine(payload, { add: addPurchase, client: supabase });
    const apart = state === 'saved' && !queued ? await ownBill(supabase, { id: payload.id, tenantId: currentTenantId }) : null;
    dupSaving.current = false;
    setAddLoading(false);
    const closed = dupNo.current !== no;
    if (again?.notice) removeNotification?.(again.notice);
    if (!closed) setDupSent(null);
    if (state !== 'saved') console.error('[purchase] duplicate not saved:', state, error);
    if (state === 'unsure') {
      if (closed) { settleLeftDuplicate({ payload }); return; }
      refetchPurchases?.();
      const notice = addNotification(`The purchase could not be confirmed (${error?.message || error}). It may have been saved. Press Save again: it is not booked twice. If you close this, check the Purchases list first.`, 'error', 0);
      setDupSent({ payload, notice });
      return;
    }
    if (state === 'refused') { addNotification('Duplicate failed: ' + (error?.message || error), 'error'); return; }
    if (!queued) refetchPurchases?.();
    if (apart) {
      console.error('[purchase] duplicate not given a bill of its own:', apart);
      addNotification(`Purchase duplicated, but it may stand on the list as part of another bill of this supplier (${apart.message}). Its amount and stock are right. Do not duplicate it again.`, 'error', 0);
    } else addNotification('Purchase duplicated', 'success');
    if (!closed) closeDuplicate();
  };

  // Bound each network step so a stalled request can't leave the form stuck
  // on "Saving…" forever (the 4-hop client chain was hanging on weak links).
  const withTimeout = (p, ms, label) => Promise.race([
    p,
    new Promise((_, rej) => setTimeout(() => rej(new Error(`${label} timed out — check connection and retry`)), ms)),
  ]);

  // Delete a bill or one line of it: the explaining dialog, then
  // delete_purchase on the server (stock, batch, supplier balance and the
  // bill's own cash entries all taken back). Used to be window.confirm and a
  // browser-side deleted_at that left the stock behind.
  const [deletePurchaseTarget, setDeletePurchaseTarget] = useState(null); // { bill, line }
  const handleDeletePurchase = (pur) => {
    const bill = registerBills.find(b => b.lines.some(l => l.id === pur.id));
    if (!bill) return;
    setDeletePurchaseTarget({ bill, line: bill.lines.length > 1 ? pur : null });
  };
  const canEditPurchases = hasPermission?.('purchases', 'edit') !== false;

  // From the Supplier ledger: "Edit bill" opens the bill's editor here, and
  // closing it (saved or not) goes back to the ledger.
  const [handBack, setHandBack] = useState(() => location.state?.back || null);
  const [pendingEditBill, setPendingEditBill] = useState(() => location.state?.editBillId || null);
  useEffect(() => {
    if (location.state?.editBillId) navigate(location.pathname, { replace: true, state: null });
  // eslint-disable-next-line react-hooks/exhaustive-deps -- once, on arrival
  }, []);
  // Edit bill can take a payment too, and the server does not have a bill that waits here.
  const openEdit = (b) => { if (b.notSent) addNotification(NOT_SENT, 'info'); else setEditBillTarget(b); };
  useEffect(() => {
    if (!pendingEditBill) return;
    const b = registerBills.find(x => x.id === pendingEditBill || x.lines.some(l => l.id === pendingEditBill));
    if (b) { setPendingEditBill(null); openEdit(b); }
  // eslint-disable-next-line react-hooks/exhaustive-deps -- openEdit is new on every render
  }, [pendingEditBill, registerBills]);
  const editPaid = useRef(null);   // { bill, paid } or { bill, look }: what the person was told about what is paid on it
  const closeEdit = () => {
    setEditBillTarget(null);
    if (handBack) { const b = handBack; setHandBack(null); navigate(b.to); }
  };

  const handleSaveReturn = async (data) => {
    setReturnLoading(true);
    try {
      const { error } = await addReturn({
        ...data,
        id: generateRef('PRN'), // Purchase Return Note
      });
      if (error) {
        console.error('[Return] RPC error:', error);
        addNotification('Return failed: ' + (error.message || error.details || JSON.stringify(error)), 'error');
        return;
      }
      setReturnTarget(null);
      addNotification('Return processed — stock updated ✓', 'success');
    } catch (e) {
      console.error('[Return] Exception:', e);
      addNotification('Return failed: ' + e.message, 'error');
    } finally {
      setReturnLoading(false);
    }
  };

  // ── Keyboard: N opens a new purchase from the Returns tab too ────────────────
  // (The register binds N itself while it is on screen.)
  useEffect(() => {
    if (activeTab !== 'returns' || showAddModal) return undefined;
    const k = (e) => {
      if (/^(INPUT|TEXTAREA|SELECT)$/.test(e.target.tagName) || e.target.isContentEditable || e.metaKey || e.ctrlKey || e.altKey) return;
      if (dialogOpen()) return;
      if (e.key === 'n' || e.key === 'N') { e.preventDefault(); setShowAddModal(true); }
    };
    document.addEventListener('keydown', k);
    return () => document.removeEventListener('keydown', k);
  }, [activeTab, showAddModal]);

  // The bill in the side panel, looked up afresh each render so a payment or
  // an edit made from the panel shows at once. Gone (deleted): the panel shuts.
  const detailBill = useMemo(() => (detailId ? registerBills.find(b => b.id === detailId) || null : null), [detailId, registerBills]);
  const looksAt = detailBill || editBillTarget;
  useOpenedLines({ tenantId: currentTenantId, opened: looksAt?.id, about: (looksAt?.lines || []).map((l) => l.id), purchases, supplierPayments, readAgain: refetchPurchases });
  const detailModel = useMemo(() => {
    if (!detailBill) return null;
    const sup = (suppliers || []).find(x => x.id === detailBill.supplier_id);
    return buildVoucherModel({
      bill: detailBill,
      supplier: { ...sup, name: sup?.name || detailBill.supplier_name, __homeStateCode: String(businessProfile?.gst_no || '').slice(0, 2) },
      productById,
    });
  }, [detailBill, suppliers, businessProfile, productById]);
  const detailPayments = useMemo(() => {
    if (!detailBill) return 0;
    const ids = new Set(detailBill.lines.map(l => l.id));
    return (supplierPayments || []).filter(p => !p.deleted_at && p.purchase_id && ids.has(p.purchase_id)).length;
  }, [detailBill, supplierPayments]);

  const lineHandlers = {
    onHistory: (l) => setHistoryProduct(products.find(x => x.id === l.linked_product_id) || { id: l.linked_product_id, name: productNameById[l.linked_product_id] }),
    onDuplicate: (l) => setDupTarget(l),
    onReturn: (l) => setReturnTarget({ purchase: l, product: products.find(x => x.id === l.linked_product_id), supplier: suppliers.find(s => s.id === l.supplier_id) }),
    onDelete: (l) => handleDeletePurchase(l),
  };

  // ── GSTR-3B reminder lists (board wpgst-06) ───────────────────────────────────
  // /purchases?gst=none|nobillno&from=&to=, with the server's bill keys in the
  // navigation state when GSTR-3B sent us here.
  const reminderMode = searchParams.get('gst');
  const reminder = reminderMode === 'none' || reminderMode === 'nobillno' ? {
    mode: reminderMode,
    from: searchParams.get('from') || `${today.slice(0, 7)}-01`,
    to: searchParams.get('to') || today,
    billKeys: Array.isArray(location.state?.billKeys) ? location.state.billKeys : null,
  } : null;
  const openNoGst = () => {
    const next = new URLSearchParams(searchParams);
    next.set('gst', 'none'); next.set('from', `${today.slice(0, 7)}-01`); next.set('to', today);
    setSearchParams(next);
  };
  const closeReminder = () => {
    const next = new URLSearchParams(searchParams);
    ['gst', 'from', 'to'].forEach((k) => next.delete(k));
    setSearchParams(next, { replace: true, state: null });
  };

  if (purLoading || prodLoading) return <PageSkeleton cards={3} rows={8} />;

  // ── Edit a whole bill: a page of its own (board wpgst-05) ─────────────────────
  const gstAnswers = { taxColumns, billGst, tenantId: currentTenantId, business: businessProfile, askGst, readProfile: reloadBusinessProfile };
  if (editBillTarget) {
    const heading = { title: 'Edit bill', subtitle: `${billNoAll(editBillTarget) || voucherNo(editBillTarget)}${editBillTarget.date ? ` · saved ${fmtDate(editBillTarget.date)}` : ''}` };
    return (
      <div className="mx-auto flex w-full max-w-[1180px] flex-col pb-16">
      <BillFormWaits {...heading} {...gstAnswers} onCancel={closeEdit}>
      {(known) => (
      <BillEditForm
        bill={editBillTarget}
        suppliers={suppliers}
        products={products}
        productNameById={productNameById}
        purchases={purchases}
        waitsOn={waitsOn}
        refused={refusedOn(editBillTarget)}
        saving={billSaving}
        onCancel={() => { if (!billSaving) closeEdit(); }}
        taxEnabled={known.taxColumns === true}
        billGst={known.billGst === true}
        business={known.business}
        noProfile={known.noProfile}
        savedCopy={known.savedCopy}
        onSaveSupplierGstin={setSupplierGstin}
        {...heading}
        onSave={async (payload) => {
          const linesNow = editBillTarget.lines.map((l) => (purchases || []).find((x) => x.id === l.id) || l);
          setBillSaving(true);
          let paying = null;   // the bill, held for "Pay now" until this Save is done
          if (payload.paidNow > 0) {
            // "Already paid" when the amount was typed, by the form's own rule: a cash bill
            // made Credit starts unpaid. Or what the person was told here since.
            const paidBy = (lines) => sumPaid(linesBeforePay(lines, [], payload.paymentType));
            const paidThen = payload.paidSeen ?? paidBy(editBillTarget.lines);
            const told = editPaid.current?.bill === editBillTarget ? editPaid.current : null;
            const stop = (text) => { setBillSaving(false); addNotification(`Nothing was saved: ${text}`, 'error'); return { lines: [] }; };
            paying = await holdBills(linesNow, payload.supplierId);
            if (!paying) {
              return stop(`${ON_THE_WAY} and press Save again.`);
            }
            const kept = payload.lines.filter((l) => l.id).map((l) => linesNow.find((x) => x.id === l.id) || { id: l.id });
            const paidIs = paidBy((await paidOnServer(kept)) || kept);
            if (differs(paidIs, paidThen) && !told?.look && (!told || differs(paidIs, told.paid))) {
              paying.letGo();
              refetchPurchases?.();
              editPaid.current = { bill: editBillTarget, paid: paidIs };
              return stop(`${formatCurrency(paidIs)} is paid on this bill now. It was ${formatCurrency(paidThen)} when you entered the amount. Check "Pay now", then press Save again.`);
            }
            const held = isHeld(linesNow);
            if (held && !payReading) checkPaid();
            const theirs = held ? { say: 'go' } : await askWhole(editBillTarget.supplier_id, { amount: payload.paidNow });
            if (theirs.say !== 'go') {
              paying.letGo();
              setBillSaving(false);
              addNotification(theirs.words.replace('Nothing was sent', 'Nothing was saved'), 'error');
              return { lines: [] };
            }
            const answer = held ? 'stop' : await askLost(linesNow, {
              amount: payload.paidNow,
              // a line added now may take a share of the money: which line gets what is not known yet
              slices: payload.lines.every((l) => l.id) ? billEditPaymentSlices(payload.lines, asIfSent(linesBeforePay(linesNow, purchases, payload.paymentType), waitsOn), [], payload.paidNow).map((x) => ({ ...x, method: 'CASH', date: payload.date })) : [],
            });
            if (answer !== 'go') paying.letGo();
            if (answer === 'gone') return { lines: [] };
            if (answer !== 'go') {
              setBillSaving(false);
              editPaid.current = { bill: editBillTarget, look: true };   // told to check what is paid
              addNotification(answer === 'no' ? 'Nothing was saved.'
                : 'Nothing was saved: an earlier payment on this bill had no plain yes, so the bill is read again first. Check what is paid, then press Save again.', 'error');
              return { lines: [] };
            }
          }
          // How far the save got, so a failure says what is already in
          // the books instead of claiming nothing changed.
          let stage = 'bill';
          // What the server said about each added line; the form keeps it for
          // the next Save, so that no line is booked twice.
          const learned = [];
          try {
            // An earlier Save of this form may have booked an added line and
            // lost the answer, or saved it without joining it to the bill.
            // Those are settled first: the line is then one of the bill's
            // lines, and edit_purchase_bill takes it with today's figures.
            const billId = payload.billId;
            const { supabase } = await import('../../lib/supabase');
            const note = (l, r) => {
              const at = learned.findIndex((x) => x.key === l.key);
              if (at >= 0) learned.splice(at, 1);
              learned.push({ key: l.key, ...r });
            };
            const join = async (l, sent) => {
              const error = await joinBill(supabase, { id: sent.id, billId, tenantId: currentTenantId });
              l.id = sent.id;
              note(l, { state: error ? 'apart' : 'saved', payload: sent });
              if (error) throw Object.assign(error, { stage: 'join' });
            };
            const send = async (l, sent, again) => {
              const { state, error, queued } = await saveLine(sent, { add: addPurchase, client: supabase });
              if (state === 'saved') {
                if (queued) {
                  l.id = sent.id;
                  note(l, { state: 'apart', payload: sent });
                  throw Object.assign(new Error('it is waiting on this computer to be sent'), { stage: 'join' });
                }
                await join(l, sent);
                return true;
              }
              note(l, { state, payload: sent });
              if (state === 'unsure') throw Object.assign(new Error(error?.message || String(error)), { stage: 'unsure' });
              if (!again) throw error;
              return false;     // the first try saved nothing: a new line again
            };
            for (const l of payload.lines) {
              if (l.sent?.state === 'unsure') await send(l, l.sent.payload, true);
              else if (l.sent?.state === 'apart') await join(l, l.sent.payload);
            }

            // Lines split on whether they already exist. edit_purchase_bill
            // refuses an id it does not know -- deliberately, because a
            // partial payload used to orphan lines on the old header -- so
            // added lines cannot go through it and are inserted the way any
            // purchase is, by process_purchase.
            const keptLines = payload.lines.filter(l => l.id);
            const newLines  = payload.lines.filter(l => !l.id);

            const { error } = await withTimeout(editPurchaseBill({
              ...payload,
              lines: keptLines,
              userId: currentUser?.id,
              accountId: accountForMethod(payAccounts, payload.paymentType),
            }), 20000, 'Save bill');
            if (error) throw error;
            stage = 'lines';

            // Added lines, after the edit. Before it, they would be part of
            // the bill the RPC then checks its payload against, and it would
            // refuse the save for lines it had just been given.
            const supplierName = suppliers.find(s2 => s2.id === payload.supplierId)?.name || '';
            for (const l of newLines) {
              await send(l, {
                id: generateRef('PUR'),
                linked_product_id: l.linked_product_id,
                supplier_id: payload.supplierId,
                supplier_name: supplierName,
                quantity: l.quantity,
                unit_cost: l.unit_cost,
                total_amount: l.total_amount,
                payment_type: payload.paymentType,
                date: payload.date,
                notes: l.notes,
                bill_no: payload.billNo || null,
                userId: currentUser?.id,
                taxParams: l.taxParams || undefined,
                billGst: l.billGst || undefined,
              }, false);
            }

            // A part payment is recorded AFTER the bill saves, and as a real
            // payment via settle_purchase_payment -- never by writing
            // paid_amount, which would leave the bill and the supplier's
            // balance disagreeing. Allocated oldest line first, the same way
            // the entry form and mobile do it.
            let payNote = '';
            if (payload.paidNow > 0) {
              stage = 'payment';
              // Against the SAVED lines (an added line has its id by now),
              // oldest line first.
              const slices = billEditPaymentSlices(payload.lines, asIfSent(linesBeforePay(linesNow, purchases, payload.paymentType), waitsOn), [], payload.paidNow);
              let done = 0;
              for (const sl of slices) {
                const { error: payErr, sentAs } = await payLine({
                  by: paying.by, supplierId: payload.supplierId, purchaseId: sl.purchaseId, amount: sl.amount,
                  method: 'CASH', date: payload.date,
                });
                if (payErr) {
                  // Never swallowed, never "nothing was changed": the bill
                  // is saved, and checkPaid reads it again.
                  console.error('[purchases] bill edit payment failed after', done, payErr);
                  const f = billPaymentFailure(payErr, { done, amount: payload.paidNow });
                  sayPayFailed(f, sl.purchaseId, sentAs, editBillTarget);
                  closeEdit();
                  checkPaid();
                  return;
                }
                done = Math.round((done + sl.amount) * 100) / 100;
              }
              payNote = ` · ${formatCurrency(done)} paid`;
              if (Math.abs(done - payload.paidNow) > 0.005) {
                addNotification(`Only ${formatCurrency(done)} of ${formatCurrency(payload.paidNow)} could be placed against this bill's lines; the rest was not recorded.`, 'error', 0);
              }
            }

            addNotification(`Bill updated — ${payload.lines.length} lines${payNote}`, 'success');
            closeEdit();
            checkPaid();
          } catch (e) {
            console.error('[purchases] bill edit failed at', e?.stage || stage, e);
            if (e?.stage) {
              refetchPurchases?.();
              addNotification(e.stage === 'join'
                ? `An added line is saved, but it has not joined this bill yet (${e.message}). Press Save again on this page: it is not booked twice. If you leave now, the line stays on the Purchases list as its own bill.`
                : `An added line could not be confirmed (${e.message}). It may have been saved. Press Save again on this page: it is not booked twice. If you leave now, check the Purchases list before adding it again.`, 'error', 0);
              return { lines: learned };
            }
            const f = classifyWrite(e, { noun: stage === 'bill' ? 'bill' : 'line' });
            if (f.maySaved) {
              // A dropped connection may have saved: never "nothing was
              // changed". Read the bill again and say so.
              refetchPurchases?.();
              addNotification(`${f.title}: ${f.detail}. It may have been saved; the list is being read again, check the bill before saving again.`, 'error', 0);
            } else if (stage === 'bill') {
              // The RPC is one transaction, so a refusal moved nothing.
              addNotification('Could not save the bill: ' + f.detail + ' — nothing was changed.', 'error');
            } else {
              // The edit itself saved; an added line was refused.
              refetchPurchases?.();
              addNotification('The bill saved, but an added line was not: ' + f.detail, 'error', 0);
            }
          } finally { paying?.letGo(); setBillSaving(false); }
          return { lines: learned };
        }}
      />
      )}
      </BillFormWaits>
      </div>
    );
  }

  // ── New purchase: a page of its own (mockup purchases-12) ────────────────────
  if (showAddModal) {
    const leaveNew = () => { setShowAddModal(false); setReorderId(null); };
    return (
      <div className="mx-auto flex w-full max-w-[1180px] flex-col pb-16">
        <BillFormWaits title="New purchase" {...gstAnswers} onCancel={leaveNew}>
        {(known) => (
        <MultiPurchaseForm
          products={products}
          suppliers={suppliers}
          warehouses={warehouses}
          purchases={purchases}
          onSave={handleSaveMultiPurchase}
          loading={addLoading}
          onCreateProduct={handleCreateProduct}
          initialProductId={reorderId}
          onBack={leaveNew}
          taxEnabled={known.taxColumns === true}
          billGst={known.billGst === true}
          business={known.business}
          savedCopy={known.savedCopy}
          onSaveSupplierGstin={setSupplierGstin}
        />
        )}
        </BillFormWaits>
      </div>
    );
  }

  const th = 'px-3.5 py-2.5 text-left font-tight text-[12px] font-semibold text-mute border-b border-line whitespace-nowrap';
  const td = 'px-3.5 py-[11px] border-b border-sep align-middle';

  return (
    // Capped and centred, so a row's item and its amount stay close together
    // on a wide monitor.
    <div className="mx-auto flex w-full max-w-[1180px] flex-col pb-16">
      {/* Bills / Returns, with the page's main action on the same line. */}
      <div className="m-rise mb-[18px] flex items-end gap-3 border-b border-line" style={{ '--i': 0 }}>
        <Tabs className="flex-1 border-b-0" ariaLabel="Purchases" value={activeTab} onChange={setActiveTab}
          items={[
            { key: 'purchases', label: 'Bills', count: allBills.length },
            { key: 'returns', label: 'Returns', count: purchaseReturns.length },
          ]} />
        <Button className="mb-1.5" onClick={() => setShowAddModal(true)} aria-label="New purchase">
          New purchase
          <kbd className="hidden rounded-[5px] bg-white/20 px-1.5 py-px font-tight text-[11px] font-semibold text-white sm:inline">N</kbd>
        </Button>
      </div>

      {activeTab === 'purchases' && reminder && (
        <GstReminderBills
          bills={registerBills}
          mode={reminder.mode}
          from={reminder.from}
          to={reminder.to}
          billKeys={reminder.billKeys}
          productById={productById}
          onClose={closeReminder}
          onEdit={(b) => { if (!payTarget) openEdit(b); }}
          onOpenBill={(b) => { if (!payTarget) setDetailId(b.id); }}
        />
      )}

      {activeTab === 'purchases' && !reminder && <WaitingPayments waiting={waitingPayments} suppliers={suppliers} onReadAgain={refetchPurchases} onTakeBack={takeBackPayment} />}
      {activeTab === 'purchases' && !reminder && (
        <BillRegister
          bills={registerBills}
          today={today}
          month={summary}
          suppliers={suppliers}
          productById={productById}
          voucherNoOf={voucherNo}
          onNew={() => setShowAddModal(true)}
          onPay={(b) => openPay([b])}
          onBulkPay={(bs) => openPay(bs)}
          paying={!!payTarget}
          onOpenBill={(b) => setDetailId(b.id)}
          onPayments={(b) => setPaymentsTarget(b)}
          onEdit={openEdit}
          onHistory={lineHandlers.onHistory}
          onDuplicate={lineHandlers.onDuplicate}
          onReturn={lineHandlers.onReturn}
          onDelete={lineHandlers.onDelete}
          onDeleteBill={(b) => setDeletePurchaseTarget({ bill: b, line: null })}
          onNoGst={taxColumns === true && gstFieldsShown(businessProfile) ? openNoGst : null}
          onSetStatus={async (b, st) => {
            const err = await setBillStatus(b, st, updatePurchaseStatus);
            if (err) { console.error('[purchases] status change refused:', err); addNotification(`Not changed: ${err.message || err}`, 'error'); }
          }}
        />
      )}

      {/* Returns (mockup purchases-11): debit notes, newest first as loaded. */}
      {activeTab === 'returns' && (
        <>
          <p className="m-rise -mt-1.5 mb-3.5 text-[12px] text-mute" style={{ '--i': 1 }}>
            Debit notes. A return is started from a bill&apos;s line, with &ldquo;Return to supplier&rdquo;.
          </p>
          <div className="m-rise overflow-x-auto" style={{ '--i': 2 }}>
            <table className="w-full border-collapse text-[13px] text-ink">
              <thead>
                <tr>
                  <th className={th}>Date</th><th className={th}>Debit note</th><th className={th}>Product</th>
                  <th className={th}>Supplier</th><th className={`${th} text-right`}>Qty</th>
                  <th className={`${th} text-right`}>Total</th><th className={th}>Reason</th>
                </tr>
              </thead>
              <tbody>
                {purchaseReturns.length === 0 && (
                  <tr><td colSpan={7} className="px-3.5 py-12 text-center text-body">No purchase returns yet</td></tr>
                )}
                {purchaseReturns.map((ret) => {
                  const product = products.find(p => p.id === ret.product_id);
                  const supplier = suppliers.find(s => s.id === ret.supplier_id);
                  return (
                    <tr key={ret.id} className="[&>td]:transition-colors [&>td]:duration-(--dur-press) hover:[&>td]:bg-tile">
                      <td className={`${td} whitespace-nowrap`}>{fmtDate(ret.date, { year: String(ret.date || '').slice(0, 4) !== today.slice(0, 4) })}</td>
                      <td className={`${td} whitespace-nowrap font-tight font-semibold`}>{ret.id}</td>
                      <td className={td}>{product?.name || ret.product_name || 'Unknown'}</td>
                      <td className={`${td} max-w-[220px] truncate`} title={supplier?.name || ret.supplier_name || ''}>{supplier?.name || ret.supplier_name || '—'}</td>
                      <td className={`${td} text-right font-tight tabular-nums`}>−{ret.quantity}</td>
                      <td className={`${td} text-right font-tight tabular-nums`}>{formatCurrency(ret.total_amount)}</td>
                      <td className={`${td} text-body`}>{ret.reason || '—'}</td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
          {purchaseReturns.length > 0 && (
            <div className="m-rise px-1 pt-3.5 text-[13px] text-body" style={{ '--i': 3 }}>
              {purchaseReturns.length} return{purchaseReturns.length === 1 ? '' : 's'}
            </div>
          )}
        </>
      )}

      {/* One bill, opened (mockup purchases-03). */}
      <BillDetailPanel
        bill={detailBill}
        model={detailModel}
        paymentsCount={detailPayments}
        onClose={() => setDetailId(null)}
        onPrint={(b) => printVoucher(b)}
        {...(payTarget ? NOT_WHILE_PAYING : {
          onPay: (b) => openPay([b]), onPayments: (b) => setPaymentsTarget(b), onEdit: openEdit, ...lineHandlers,
        })}
      />


      {/* Part payments against this bill.
          Correcting one was only possible from the Supplier Ledger, which is
          not where someone looking at a bill marked "still due" is standing. */}
      <Dialog open={!!paymentsTarget} onClose={() => setPaymentsTarget(null)} title="Payments"
        subtitle={paymentsTarget ? `Part payments recorded against ${billNoAll(paymentsTarget) || voucherNo(paymentsTarget)}` : ''}>
        {paymentsTarget && (
          <BillPaymentsModal
            bill={paymentsTarget}
            payments={supplierPayments}
            onClose={() => setPaymentsTarget(null)}
            onEdit={(id, amount) => editSupplierPayment(id, { amount })}
            onDelete={(id) => deleteSupplierPayment(id)}
          />
        )}
      </Dialog>

      {/* What this item has cost, purchase by purchase. */}
      <Dialog open={!!historyProduct} onClose={() => setHistoryProduct(null)} width={680}
        title="Price history" subtitle={historyProduct?.name || ''}>
        {historyProduct && <PriceHistory product={historyProduct} purchases={purchases} />}
      </Dialog>

      {/* Duplicate Purchase — prefilled single form, saves as new */}
      <Dialog open={!!dupTarget} onClose={leaveDuplicate} width={600} title="Duplicate Purchase"
        subtitle={dupTarget ? `Creates a new purchase from ${dupTarget.bill_no || voucherNo({ ...dupTarget, lines: [dupTarget] })}` : ''}>
        {dupTarget && (
          <PurchaseForm
            products={products}
            suppliers={suppliers}
            purchases={purchases}
            onSave={handleDuplicateSave}
            loading={addLoading}
            onCancel={leaveDuplicate}
            unconfirmed={!!dupSent}
            initialData={{ ...dupTarget, date: todayISOInAppTZ() }}
          />
        )}
      </Dialog>

      {/* Pay one bill, or several of one supplier's bills. */}
      <Dialog open={payHeld} onClose={cancelPay} title="Record payment" subtitle={payTarget?.supplier_name || ''} width={440}
        footer={(
          <>
            <Button variant="secondary" className="!flex-none px-[18px]" onClick={cancelPay}>Cancel</Button>
            <Button onClick={() => checkPaid()} disabled={payReading || payWaits}>{payReading || payWaits ? 'Checking…' : 'Reload and check'}</Button>
          </>
        )}>
        <p data-testid="pay-held" className="text-[13px] text-body">
          {payWaits ? 'Another payment here is still on its way. ' : 'The last payment here had no plain yes from the server. '}
          {payWaits ? 'Paying waits for its answer.' : payReading ? 'The bill is being read again first, to say what is still due.' : 'The bill could not be read again yet. Paying waits until it is.'}
        </p>
      </Dialog>
      <PayBillsDialog
        target={payHeld ? null : payTarget}
        due={payTarget ? dueOf(payTarget) - (payTarget.waiting || 0) : 0}
        overdue={(payTarget?.bills || []).reduce((s2, b) => s2 + (b.overdue || 0), 0)}
        voucherNoOf={voucherNo}
        amount={payAmount} setAmount={(v) => { setPayTyped(true); setPayAmount(v); }}
        method={payMethod} setMethod={setPayMethod}
        date={payDate} setDate={setPayDate}
        submitting={paySubmitting}
        refused={payRefused}
        onSubmit={submitPay}
        onClose={() => { if (!paySubmitting || payLooking) cancelPay(); }}
      />

      <DeletePurchaseDialog target={deletePurchaseTarget} cur={businessProfile?.currencySymbol || '₹'}
        productName={(l) => productNameById[l?.linked_product_id] || l?.notes || ''}
        payments={supplierPayments} returns={purchaseReturns}
        canEdit={canEditPurchases} hold={purHold}
        offline={isElectron() && typeof navigator !== 'undefined' && navigator.onLine === false}
        deletePurchase={removePurchase}
        onClose={() => setDeletePurchaseTarget(null)}
        onReread={async () => { await refetchPurchases?.(); }}
        onDone={(t, res, f) => {
          setDeletePurchaseTarget(null);
          if (detailId && t.bill.id === detailId && f.wholeBill) setDetailId(null);
          addNotification(res?.data?.already_deleted
            ? 'That purchase was already deleted.'
            : `${f.wholeBill ? `Bill ${billNoShort(t.bill) || voucherNo(t.bill)}` : 'The line'} deleted.${f.products ? ' Its stock was taken back out.' : ''}`, 'success');
        }} />

      {/* Return to Supplier */}
      <Dialog open={!!returnTarget} onClose={() => { if (!returnLoading) setReturnTarget(null); }}
        title="Return to Supplier" subtitle="Debit note. Stock will be taken out.">
        {returnTarget && (
          <PurchaseReturnForm
            purchase={returnTarget.purchase}
            product={returnTarget.product}
            supplier={returnTarget.supplier}
            warehouses={warehouses}
            onSave={handleSaveReturn}
            loading={returnLoading}
            onCancel={() => setReturnTarget(null)}
          />
        )}
      </Dialog>
    </div>
  );
};

export default PurchasesPage;
