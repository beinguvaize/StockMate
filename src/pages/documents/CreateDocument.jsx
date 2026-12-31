import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { useLocation, useNavigate, useSearchParams } from 'react-router-dom';
import {
  ChevronLeft, AlertCircle, FileText, FileCheck, Wallet,
  RotateCcw, ReceiptText, Truck, FileSpreadsheet, FilePen, Copy,
} from 'lucide-react';
import {
  isLegacyManualType, invoiceOnlyPartyMissing, invoiceOnlyClient, invoiceOnlyDoc,
} from '../../lib/invoiceOnly';
import { Button } from '../../components/ui/button';
import { Input } from '../../components/ui/input';
import { Seg, Switch } from '../../components/documents/DocParts';
import { classifyWrite } from '../../lib/serverReach';
import { supabase } from '../../lib/supabase';
import { duplicateInvoiceDraft } from '../../lib/duplicateInvoice';
import { sameIdOutcome } from '../../lib/sameIdResend';
import { checkPayment, checkedText, pendingPayment, repeatText, unsurePayment } from '../../lib/clientPaymentCheck';
import { onPending } from '../../lib/unsurePayments';
import { formatShortDateTime, todayISOInAppTZ, generateRef } from '../../lib/utils';
import { SALE_NOT_SAVED_OFFLINE, saleFailureMessage } from '../sales/lib/saleSaveOutcome';
import { dateBounds, dateProblem } from '../../lib/billDate';
import InvoiceTemplate from '../../components/invoice/InvoiceTemplate';
import { useTenant } from '../../context/TenantContext';
import { useNotifications } from '../../context/NotificationContext';
import { useSales } from '../../hooks/useSales';
import { isElectron } from '../../lib/offline/hookAdapter';
import { localFirstEnabled } from '../../lib/offline/mode';
import { useInventory } from '../../hooks/useInventory';
import { useEstimates } from '../../hooks/useEstimates';
import { usePeople } from '../../hooks/usePeople';
import { useWaitingInvoices } from '../../hooks/useWaitingInvoices';
import { shareToWhatsApp } from '../../lib/gstEngine';
import { shadowEstimate } from '../../lib/rustcore/estimateShadow';
import { documentGst, estimateDiscountTotal, documentFinalTotal, documentPaidNow, estimateGrandTotal, blankDocLine } from '../../lib/documentTotals';
import { tierPrice } from '../../lib/priceResolver';
import { openBillsOf, clientSettlementBlocker, creditInvoiceTakesMoney, paymentInSavedText, CREDIT_INVOICE_PAID_MSG } from '../../lib/documentLedger';
import { money } from '../../lib/clientView';
import { billSentFirst } from '../../lib/billSentFirst';
import { PartyPicker, DocItemGrid, TotalsPanel, Field, SaveToast, inr } from '../../components/documents/DocParts';

// Was `${p}-${time}` with no random part: two documents in one millisecond
// shared an id. generateRef keeps the prefix and is collision-proof.
const genId = (p) => generateRef(p);

// ── Document-type registry ───────────────────────────────────────────────
// One shell, many documents. Each entry tunes the header, number series,
// whether GST posts, the stock effect, and which save path runs. Adding a
// document = adding a row here, not a new screen.
const DOC_TYPES = {
  SALES_INVOICE:   { label: 'Sales invoice',   prefix: 'INV', icon: FileText,        gst: true,  stock: 'OUT',  party: 'Bill to',  save: 'invoice' },
  QUOTATION:       { label: 'Quotation',        prefix: 'QT',  icon: FileCheck,       gst: true,  stock: 'NONE', party: 'Quote to', save: 'estimate' },
  PAYMENT_IN:      { label: 'Payment in',       prefix: 'PMT', icon: Wallet,          gst: false, stock: 'NONE', party: 'Received from', save: 'payment', noItems: true },
  SALES_RETURN:    { label: 'Sales return',     prefix: 'SR',  icon: RotateCcw,       gst: true,  stock: 'IN',   party: 'Returned by', save: 'return' },
  CREDIT_NOTE:     { label: 'Credit note',      prefix: 'CN',  icon: ReceiptText,     gst: true,  stock: 'NONE', party: 'Credit to', save: 'return' },
  DELIVERY_CHALLAN:{ label: 'Delivery challan', prefix: 'DC',  icon: Truck,           gst: false, stock: 'OUT',  party: 'Ship to',   save: 'estimate' },
  PROFORMA:        { label: 'Proforma',         prefix: 'PI',  icon: FileSpreadsheet, gst: true,  stock: 'NONE', party: 'Bill to',   save: 'estimate' },
};

// "Invoice only" (approved Dec 2026): the switch on Sales invoice. It is the
// old Manual bill type, merged: same save path (an estimates row, doc_type
// MANUAL_INVOICE, status ACCEPTED), so no stock, payment, customer balance,
// books or GST return changes. Not a chip of its own any more.
const INVOICE_ONLY = { label: 'Invoice', prefix: 'MB', icon: FilePen, gst: true, stock: 'NONE', party: 'Bill to', save: 'manual', manual: true };

// Where each save path's documents are listed: the page a successful save
// already goes to, offered when a save could not be confirmed so the user can
// look before saving again.
// Where "Check if it saved" looks for the id a save tried (payments have none).
const TABLE_FOR_SAVE = { invoice: 'sales', estimate: 'estimates', return: 'sales_returns' };

const LIST_FOR_SAVE = {
  invoice: ['/invoices', 'Invoices'], estimate: ['/estimates', 'Estimates'], manual: ['/invoices', 'Invoices'],
  return: ['/sales', 'Sales'], payment: ['/clients', 'Clients'],
};

const SALE_NOT_READ_BACK = 'This computer may have stored it, but could not read it back, and there is no internet connection.';

// A sale that failed after the page was left. The till's own words (saleFailureMessage) speak of
// the bill on its screen and its Complete button, and neither is there any more.
const saleLeftWords = (plain) => (!plain ? undefined
  : plain === SALE_NOT_SAVED_OFFLINE ? 'This computer could not store it and there is no internet connection. Enter it again when you are connected.'
    : 'The connection dropped before the server answered.');

// What a document does, under its total (approved newdoc-03, 04, 06). Each
// line says only what that type's save path does today.
const totalsNote = (docType, party) => {
  if (docType === 'CREDIT_NOTE' && party?.name) return `Credits ${party.name}'s account. The items go back into stock.`;
  if (docType === 'SALES_RETURN' && party?.name) return `Goes back into stock and is credited to ${party.name}'s account.`;
  if (docType === 'DELIVERY_CHALLAN') return 'A challan goes with the goods. No GST and no bill: make the invoice later.';
  return undefined;
};

// The shop's today, not UTC's: between midnight and 5:30 am IST the UTC date
// is still yesterday, and a new document defaulted to it.
const todayISO = () => todayISOInAppTZ();

const CreateDocument = () => {
  const navigate = useNavigate();
  const location = useLocation();
  const [params] = useSearchParams();
  const { currentTenantId, currentTenant, businessProfile = {} } = useTenant();
  const { addNotification } = useNotifications();
  const { clients = [], sales = [], invoices = [], placeSale, addWaitingInvoice, processSalesReturn } = useSales(currentTenantId, { plan: currentTenant?.plan || 'STARTER' });
  const { products = [] } = useInventory(currentTenantId);
  const { create: createEstimate, createInvoiceOnly } = useEstimates(currentTenantId);
  // Collect Payment's own call (settle_client_payment), reused for every
  // payment in. No second copy of that write lives here.
  const { recordClientPayment } = usePeople(currentTenantId);

  // An old Manual bill link (?type=MANUAL_INVOICE, or MANUAL_BILL) opens
  // Sales invoice with Invoice only on. Otherwise the switch always opens off.
  const typeParam = params.get('type');
  const legacyManual = isLegacyManualType(typeParam);
  const initialType = DOC_TYPES[typeParam] ? typeParam : 'SALES_INVOICE';
  const [docType, setDocType] = useState(initialType);
  const [invoiceOnly, setInvoiceOnly] = useState(legacyManual);
  const onlyOn = docType === 'SALES_INVOICE' && invoiceOnly;
  const cfg = onlyOn ? INVOICE_ONLY : DOC_TYPES[docType];

  const [party, setParty] = useState(null);
  const [date, setDate] = useState(todayISO());
  const [lines, setLines] = useState([]);
  const [payMethod, setPayMethod] = useState('CASH');
  const [markPaid, setMarkPaid] = useState(true);
  const [payAmount, setPayAmount] = useState('');
  const [charges, setCharges] = useState('');       // bill-level additional charges
  const [billDiscount, setBillDiscount] = useState(''); // bill-level discount
  const [received, setReceived] = useState('');     // partial amount received
  const [notes, setNotes] = useState('');
  const [saving, setSaving] = useState(false);
  // A second press before `saving` re-renders the button would place a second
  // bill (each press makes a new id). The ref answers at once.
  const inFlight = useRef(false);
  // Invoice only: one id per document, sent again on a retry, so a save that
  // did land (connection dropped after) is answered with its number instead
  // of making a second invoice with a second number.
  const onlyDocId = useRef(null);
  const [printBill, setPrintBill] = useState(null); // manual bill → invoice template preview
  // A failed save, said in a toast (approved newdoc-09, 10): the server's
  // reason, or "may have saved" with a way to the list.
  const [failure, setFailure] = useState(null);
  // A save that may have gone through: Save stays held for this form even
  // after the toast is closed (a second press could make a second document).
  const [unsure, setUnsure] = useState(false);
  const [goOn, setGoOn] = useState(null);   // the check failed: save all the same, after a question
  // The id the last save tried, kept until it is known to be saved, so a
  // second press sends the SAME id and "Check if it saved" can look for it.
  const triedId = useRef(null);
  // Another document type is another document: its own id, and no hold or
  // note left over from the last type's unclear save.
  const forgetTry = () => {
    triedId.current = null;
    setUnsure(false);
    setGoOn(null);
    setFailure(null);
    setCheckNote('');
  };
  const [checking, setChecking] = useState(false);
  const [checkNote, setCheckNote] = useState('');
  // Save pressed before the document is complete (approved newdoc-08).
  const [tried, setTried] = useState(false);

  // The database posts every rupee this page takes in (post_sale_to_ledger
  // and post_client_payment_to_ledger, see lib/documentLedger.js). Nothing in
  // this page writes the ledger or a balance.

  const businessState = businessProfile?.state || businessProfile?.business_state || '';

  /**
   * Whether the rates typed on this document already contain the tax.
   *
   * Defaults to the shop's own setting, because that is how it prices
   * everywhere else -- the POS reads the same business_profile.tax_mode. It is
   * then changeable PER DOCUMENT, which is the thing that was missing: a shop
   * that sells inclusive over the counter still issues the occasional
   * exclusive B2B bill, and had no way to say so here.
   *
   * NOT changeable on a sales invoice. That path saves through process_sale,
   * which resolves the mode from business_profile server-side and would
   * silently overrule anything chosen here -- a toggle that does nothing is
   * worse than a label that tells the truth.
   */
  const tenantTaxMode = String(businessProfile?.tax_mode || 'EXCLUSIVE').toUpperCase();
  const [taxMode, setTaxMode] = useState(tenantTaxMode);
  useEffect(() => { setTaxMode(tenantTaxMode); }, [tenantTaxMode]);
  // Invoice only shows the same GST as the sales invoice would: the shop's
  // own mode, not changeable here (as drawn).
  const taxModeLocked = cfg.save === 'invoice' || onlyOn;
  const docTaxMode = onlyOn ? tenantTaxMode : taxMode;

  // Live GST totals — single source of truth, recomputed from the lines.
  // (lib/documentTotals: the same expressions, moved there unchanged.)
  const gst = useMemo(() => documentGst(lines, cfg.gst, businessState, party?.state, docTaxMode),
    [lines, cfg.gst, businessState, party, docTaxMode]);

  // Final payable = line totals + extra charges − bill discount.
  const finalTotal = documentFinalTotal(gst, charges, billDiscount);
  const paidNow = documentPaidNow(markPaid, finalTotal, received);

  const addLine = (p) => setLines((prev) => [...prev, {
    uid: `${p.id}-${Date.now()}`, productId: p.id, name: p.name,
    hsn: p.hsn_code || p.hsn || '', qty: 1, rate: tierPrice(p, party?.price_tier),
    disc: 0, taxRate: Number(p.taxRate) || 0,
  }]);
  const addBlankLine = () => setLines((prev) => [...prev, blankDocLine(prev.length)]);
  const patchLine = (uid, patch) => setLines((prev) => prev.map((l) => l.uid === uid ? { ...l, ...patch } : l));
  const removeLine = (uid) => setLines((prev) => prev.filter((l) => l.uid !== uid));

  const interstate = !!(party?.state && businessState && party.state.toLowerCase() !== businessState.toLowerCase());
  const lineItems = () => lines.map((l) => ({
    productId: l.productId, id: l.productId, name: l.name, quantity: Number(l.qty) || 0,
    qty: Number(l.qty) || 0, price: Number(l.rate) || 0, rate: Number(l.rate) || 0,
    taxRate: Number(l.taxRate) || 0, cess_rate: Number(l.cess) || 0, hsn_code: l.hsn,
    discountPercent: Number(l.disc) || 0,
  }));

  // Invoice only needs a real customer: blank or "Walk-in" is not one.
  const partyMissing = onlyOn ? invoiceOnlyPartyMissing(party) : !party?.name;
  const canSave = !saving && !partyMissing && (
    cfg.save === 'payment' ? Number(payAmount) > 0 : lines.length > 0
  );

  const handleSave = async () => {
    if (!canSave) { setTried(true); return; }
    if (inFlight.current || unsure) return;
    inFlight.current = true;
    try { await saveDocument(); } finally { inFlight.current = false; }
  };

  // The answer may come after the page was left: the person stays where they are, and is told whose document it was.
  const here = useRef(true);
  useEffect(() => { here.current = true; return () => { here.current = false; }; }, []);
  const tell = (words) => addNotification(here.current ? words : `${party?.name || 'Walk-in'}: ${words}`, 'success');
  const openList = (to) => { if (here.current) navigate(to); };
  // What went wrong is written on this page. Left meanwhile: it is said by name and kind, until it is closed.
  const tellFailed = (words) => { if (!here.current) addNotification(`${party?.name || 'Walk-in'}, ${cfg.label.toLowerCase()}: ${words}`, 'error', 0); };

  const saveDocument = async () => {
    setFailure(null);
    setCheckNote('');
    setSaving(true);
    // A refusal says "Not saved" and the server's reason. A dropped connection
    // may still have committed, so it says it could not confirm instead.
    // sameId: the save resends the same id (Invoice only), so pressing again
    // cannot make a second document and Save stays offered.
    // maySaved: the caller already knows the answer was unclear (placeSale's
    // own `unconfirmed`), whatever the words say.
    // left: the words for the notice when the page was left, where m speaks of the page.
    const fail = (m, { sameId = false, maySaved = false, left } = {}) => {
      const read = classifyWrite(typeof m === 'string' ? new Error(m) : m, { noun: cfg.label.toLowerCase() });
      const f = maySaved && !read.maySaved
        ? { ...read, kind: 'UNCONFIRMED', maySaved: true, title: `Couldn't confirm this ${cfg.label.toLowerCase()}` }
        : read;
      const detail = !f.maySaved ? f.detail
        : sameId ? `It may have been saved. Saving again is safe: the same invoice is sent, never a second one. ${f.detail}`
          : `It may have been saved: check the list before saving again. ${f.detail}`;
      setFailure({ title: f.title, detail, maySaved: f.maySaved, list: LIST_FOR_SAVE[cfg.save] });
      // The page is gone, and with it the id that made sending again safe.
      tellFailed(`${f.title}. ${f.maySaved ? `It may have been saved: check the list before saving it again. ${left || f.detail}` : left || f.detail}`);
      if (f.maySaved && !sameId) setUnsure(true);
      setSaving(false);
    };
    // The server refuses a date that is not real (20270223): say so here,
    // before anything is saved or queued. An emptied date on a quotation,
    // proforma, challan or payment is not refused: it means today (saved below).
    const emptyIsToday = cfg.save === 'estimate' || cfg.save === 'payment';
    const badDate = emptyIsToday && !date ? null : dateProblem(date, { what: cfg.save === 'payment' ? 'payment' : 'bill' });
    if (badDate) return fail(badDate);
    // The same id came back as a duplicate and reading it back found it: the
    // earlier, unclear try saved it. Say so; never "Not saved: duplicate key".
    const savedEarlier = () => {
      triedId.current = null;
      setSaving(false);
      tell(`This ${cfg.label.toLowerCase()} was already saved by the earlier try. Nothing was saved twice.`);
      return openList(LIST_FOR_SAVE[cfg.save][0]);
    };
    try {
      let res;
      const shadowDoc = (where) => shadowEstimate(currentTenantId, { lines, gstOn: cfg.gst, taxMode: docTaxMode, charges, billDiscount }, { gst, total: finalTotal }, {}, where);
      if (cfg.save === 'invoice') {
        // A Credit invoice with money received: the ledger trigger posts
        // nothing for CREDIT, so the money would land nowhere. Refuse it.
        if (creditInvoiceTakesMoney({ payMethod, paidNow })) return fail(CREDIT_INVOICE_PAID_MSG);
        if (!triedId.current) triedId.current = genId('SAL');
        res = await placeSale({
          id: triedId.current,
          clientId: party.id, items: lineItems(), totalAmount: finalTotal,
          paymentMethod: payMethod,
          status: markPaid ? 'COMPLETED' : (paidNow > 0 ? 'PARTIAL' : 'PENDING'),
          paidAmount: paidNow, date, discount: Number(billDiscount) || 0, note: notes || null,
        });
        // Not saved / could not confirm get the till's plain words.
        // The error itself (not only its words) goes on, so a gateway status
        // still reads "may have saved"; placeSale's own unconfirmed flag too.
        if (res?.error) {
          const plain = saleFailureMessage(res);
          const left = saleLeftWords(plain);
          // Written to this computer's queue, and only the check of it failed: it may be sent later.
          if (res.error?.reason === 'not-read-back') return fail(SALE_NOT_READ_BACK, { maySaved: true });
          // The till's words, with this page's own button.
          const said = plain?.replace(/(press|pressing) Complete again/, `$1 "Save ${cfg.label.toLowerCase()}" again`);
          // Stored nowhere: certain. With its code, or the words alone read as "may have saved" while offline.
          if (plain === SALE_NOT_SAVED_OFFLINE) return fail(Object.assign(new Error(said), { code: 'LOCAL_WRITE_FAILED' }), { left });
          if (res.unconfirmed) return fail(said || res.error, { maySaved: true, left });
          return fail(said || res.error, { left });
        }
        shadowDoc('sales-invoice');
        // No ledger write here: post_sale_to_ledger posted the paid amount
        // when process_sale inserted the sale.
        if (res?.queued) {
          // Kept on this device (desktop, or local-first web) and sent by the
          // sync engine. The server writes the invoice and its number then;
          // until that, the Invoices list shows it as waiting
          // (lib/waitingInvoice), with no number.
          await addWaitingInvoice({
            saleId: res.id, clientId: party.id, items: lineItems(),
            totalAmount: finalTotal, paidAmount: paidNow, date,
          });
          tell('Sales invoice saved on this device. It gets its number when it syncs.');
          return openList('/invoices');
        }
        tell('Sales invoice saved');
        return openList('/invoices');
      }

      if (cfg.save === 'estimate' || cfg.save === 'manual') {
        shadowDoc('estimate');
      }

      if (cfg.save === 'estimate') {
        // Quotation / Proforma / Delivery Challan — non-posting documents
        // stored in the estimates table, tagged by doc_type.
        if (!triedId.current) triedId.current = genId('EST');
        res = await createEstimate({
          id: triedId.current,
          doc_type: docType,
          estimate_date: date || todayISO(),
          client_id: party.id, client_name: party.name, client_gstin: party.gstin || null,
          client_address: party.address || null, place_of_supply: party.state || businessState || null,
          is_interstate: interstate, items: gst.items,
          taxable_amount: gst.taxable, tax_total: gst.totalTax, cgst_amount: gst.cgst,
          sgst_amount: gst.sgst, igst_amount: gst.igst,
          discount_total: estimateDiscountTotal(gst, charges, billDiscount),
          round_off: gst.roundOff, grand_total: estimateGrandTotal(cfg.gst, gst, finalTotal, charges, billDiscount),
          notes: notes || null, status: 'DRAFT',
        });
        if (res?.error) {
          const again = await sameIdOutcome(res.error, { table: 'estimates', id: triedId.current });
          if (again === 'saved') return savedEarlier();
          return fail(res.error, { maySaved: again === 'unknown' });
        }
        tell(`${cfg.label} saved`);
        return openList('/estimates');
      }

      if (cfg.save === 'manual') {
        // Invoice only (was Manual bill) — non-posting. Stored in estimates
        // (excluded from GST reports / sales / stock); printed on the invoice
        // template. Never placeSale: nothing here touches stock or money.
        // The server saves it and gives the shop's next MB- number; it needs
        // the server (no number, no invoice), so offline it is not saved.
        if (!onlyDocId.current) onlyDocId.current = genId('EST');
        res = await createInvoiceOnly(onlyDocId.current, invoiceOnlyDoc({
          party, date, businessState, interstate, gst, billDiscount, finalTotal, notes,
        }));
        if (res?.error) { console.error('[invoice only] create_invoice_only failed', res.error); return fail(res.error, { sameId: true }); }
        onlyDocId.current = null;
        const num = res.number;
        if (!res.created) {
          // A resend of an invoice that was already saved: show the list, where
          // the saved one is, not this screen's copy.
          tell(`This invoice was already saved as ${num}.`);
          setSaving(false);
          return openList('/invoices');
        }
        tell(`Invoice ${num} created`);
        // Show the printable invoice (no navigation — keep it on screen).
        setPrintBill({
          invoice_number: num, invoice_date: date, client_name: party.name,
          client_gstin: party.gstin || null, place_of_supply: party.state || '',
          items: gst.items, taxable_amount: gst.taxable, tax_total: gst.totalTax,
          cgst_amount: gst.cgst, sgst_amount: gst.sgst, igst_amount: gst.igst,
          round_off: gst.roundOff, grand_total: finalTotal, is_interstate: interstate,
          notes: notes || null, payment_status: 'PAID',
        });
        setSaving(false);
        return;
      }

      if (cfg.save === 'return') {
        // Sales Return + Credit Note both go through process_sales_return,
        // which restocks goods and credits the client (mints a credit note).
        if (!triedId.current) triedId.current = genId(cfg.prefix);
        res = await processSalesReturn({
          id: triedId.current, sale_id: null, invoice_id: null,
          client_id: party.id, client_name: party.name,
          items: lineItems(), total_amount: gst.grandTotal,
          reason: cfg.label, date,
        });
        if (res?.error) {
          const again = await sameIdOutcome(res.error, { table: 'sales_returns', id: triedId.current });
          if (again === 'saved') return savedEarlier();
          return fail(res.error, { maySaved: again === 'unknown' });
        }
        tell(`${cfg.label} saved`);
        return openList('/sales');
      }

      if (cfg.save === 'payment') {
        // Payment In — settle the party's oldest open sale by the amount.
        const open = openBillsOf(sales, party.id);
        if (!open.length) return fail('No open invoice for this party to settle.');
        // Every payment in goes through Collect Payment's server call, naming
        // the oldest open bill: one receipt, with the method and date chosen
        // here, posted to the ledger by the database (lib/documentLedger).
        // One recorded elsewhere that may have saved: checked first.
        const inDoubt = unsurePayment(currentTenantId, party.id);
        if (inDoubt) return fail(inDoubt);
        const blocked = clientSettlementBlocker(party, open[0]);
        if (blocked) return fail(blocked);
        const waiting = await billSentFirst(open[0].id);
        if (waiting) return fail(waiting);
        const r = await recordClientPayment(party.id, Number(payAmount), date || todayISO(), notes, [open[0].id], payMethod);
        // The error itself, with its status: a bare 504 may have saved.
        if (r?.cause) return fail(r.cause);
        if (!r || r.success === false) return fail(r?.error || 'The server gave no reason.');
        if (r.repeatOf) { setSaving(false); setPayAmount(''); if (!here.current) tell(repeatText(r.repeatOf)); return setCheckNote(repeatText(r.repeatOf)); }
        tell(r.queued
          ? `Payment of ${inr(payAmount)} saved on this device; it will sync when online`
          : paymentInSavedText(payAmount, open[0].id, r.answer, inr));
        return openList('/clients');
      }
    } catch (e) {
      return fail(e.message);
    }
  };

  // "Check if it saved": look for the id the save tried. Found: it saved,
  // so say so and open the list. Not there: it did not, so the typed
  // document stays and Save is offered again (same id: never a second one).
  // Could not look: nothing changes.
  const checksPayment = cfg.save === 'payment' && !!party && !!unsurePayment(currentTenantId, party.id);
  const canCheck = checksPayment || !!(triedId.current && TABLE_FOR_SAVE[cfg.save]);
  // The hold is about one client's payment: another party is not held by it,
  // and one left in doubt on any screen is held here from the start.
  const holdForPayment = useCallback(
    () => { setGoOn(null); setUnsure(!!party && !!unsurePayment(currentTenantId, party.id)); }, [party, currentTenantId]);
  useEffect(() => { if (cfg.save === 'payment') holdForPayment(); }, [cfg.save, holdForPayment]);
  // Held for a payment sent from the page this one left and came back to, or from another tab: its
  // answer comes there. Once that payment is settled, this form is free again.
  const heldFor = useRef(null);
  useEffect(() => {
    if (cfg.save !== 'payment' || !party || !unsure) { heldFor.current = null; return undefined; }
    if (checking) return undefined;   // the check says itself what it found
    if (unsurePayment(currentTenantId, party.id)) heldFor.current = { of: party.id, amount: pendingPayment(currentTenantId, party.id)?.amount };
    const look = () => {
      const was = heldFor.current;
      if (was?.of !== party.id || unsurePayment(currentTenantId, party.id)) return;
      holdForPayment(); setFailure(null);
      setCheckNote(`The earlier payment of ${money(was.amount)} ${pendingPayment(currentTenantId, party.id) ? 'had no clear answer' : 'has its answer now'}. Look at the balance before you record another one.`);
    };
    look();
    return onPending(currentTenantId, party.id, look);
  }, [cfg.save, party, unsure, checking, currentTenantId, holdForPayment]);

  const checkSaved = async () => {
    if (!canCheck || checking) return;
    setChecking(true);
    setGoOn(null);
    try {
      if (checksPayment) {
        const result = await checkPayment(supabase, currentTenantId, party.id);
        if (result.state === 'failed') {
          setGoOn(() => result.goOn);
          tellFailed('It is still not known whether it saved. Look at the list before saving it again.');
          return setFailure({ title: "Couldn't check yet", detail: 'It is still not known whether this payment saved. Try Check if it saved in a moment.', maySaved: true });
        }
        if (result.state !== 'missing') {
          tell(checkedText(result));
          return openList('/clients');
        }
        tellFailed(checkedText(result));
        setFailure(null);
        holdForPayment();   // checked now: Save comes back
        return setCheckNote(checkedText(result));
      }
      const { data, error } = await supabase.from(TABLE_FOR_SAVE[cfg.save]).select('id')
        .eq('id', triedId.current).maybeSingle();
      if (error) throw error;
      if (data) {
        triedId.current = null;
        tell(`It was saved. ${cfg.label} is in the list.`);
        return openList(LIST_FOR_SAVE[cfg.save][0]);
      }
      setFailure(null);
      setUnsure(false);
      setCheckNote('It did not save. Your document is still here: press Save.');
      tellFailed('It did not save.');
    } catch (err) {
      console.error('[documents] check after an unclear save failed', err);
      tellFailed('It is still not known whether it saved. Look at the list before saving it again.');
      setCheckNote('');
      setFailure((f) => f || { title: "Couldn't check yet", detail: 'Your document is still here. Try Check if it saved in a moment.', maySaved: true });
    } finally {
      setChecking(false);
    }
  };

  const goOnUnchecked = () => {
    const result = goOn((words) => window.confirm(words));
    if (!result) return;
    setGoOn(null); setFailure(null); setCheckNote(checkedText(result));
    holdForPayment();
  };

  // ?client=<id>: the party filled in, when the page was opened for one client
  // (Issue credit note on an invoice). Only fills an empty party, once.
  const clientParam = params.get('client');
  useEffect(() => {
    if (!clientParam || party) return;
    const c = clients.find((x) => String(x.id) === String(clientParam));
    if (c) setParty(c);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [clientParam, clients]);

  // ?duplicate=<invoice id>: a NEW sales invoice filled from an old one
  // (lib/duplicateInvoice): client, items, prices and notes. Never payments,
  // e-Way bill, IRN, number or date. Applied once, when the invoice is loaded.
  const duplicateId = params.get('duplicate');
  // One that waits is read once the clients are here: it is copied once, with its client.
  const copyable = useWaitingInvoices(duplicateId && clients.length ? currentTenantId : null, { invoices, clients });
  const [dupSource, setDupSource] = useState(null);
  useEffect(() => {
    if (!duplicateId || dupSource) return;
    const src = copyable.find((i) => String(i.id) === String(duplicateId));
    if (!src) return;
    const draft = duplicateInvoiceDraft(src, clients);
    setDocType('SALES_INVOICE');
    if (draft.party) setParty(draft.party);
    setLines(draft.lines);
    setNotes(draft.notes);
    setMarkPaid(false);
    setReceived('');
    setDupSource(draft.source);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [duplicateId, copyable, clients]);

  // Where "back" goes, as its words: the page that opened this one says what
  // it is (the Invoices list passes "Invoices"); otherwise just "Back".
  const backLabel = location.state?.from || 'Back';
  const goBack = () => navigate(-1);
  const partyMeta = cfg.noItems ? 'Payment' : cfg.label;
  // What is missing, said beside Save once Save was pressed (newdoc-08).
  const missingParty = partyMissing;
  const missingBody = cfg.save === 'payment' ? !(Number(payAmount) > 0) : lines.length === 0;
  const showMissing = tried && !saving && (missingParty || missingBody);
  const missingWords = cfg.save === 'payment'
    ? (missingParty && missingBody ? 'Add a party and the amount received to save' : missingParty ? 'Add a party to save' : 'Enter the amount received to save')
    : (missingParty && missingBody ? 'Add a party and at least one item to save' : missingParty ? 'Add a party to save' : 'Add at least one item to save');
  useEffect(() => { if (tried && !missingParty && !missingBody) setTried(false); }, [tried, missingParty, missingBody]);

  return (
    <div className="flex flex-col pb-16">
      {/* Header: back, title, cancel and save (approved newdoc-01) */}
      <div className="m-rise mb-[18px] flex flex-wrap items-center gap-3.5">
        <button type="button" onClick={goBack}
          className="m-press inline-flex items-center gap-1.5 font-tight text-[13px] font-semibold text-body hover:text-ink">
          <ChevronLeft size={15} /> {backLabel}
        </button>
        <h3 className="font-tight text-[20px] font-semibold tracking-[-0.02em] text-ink">Create {cfg.label.toLowerCase()}</h3>
        {onlyOn && (
          <span className="rounded-pill bg-ink px-2.5 py-[3px] font-tight text-[11.5px] font-semibold text-white">Invoice only</span>
        )}
        <span className="flex-1" />
        {unsure && (
          <span role="status" className="inline-flex items-center gap-2 text-[12.5px] text-amber-text">
            <AlertCircle size={15} /> It may already be saved. Your document is kept here.
            {canCheck && (
              <button type="button" disabled={checking} onClick={checkSaved} className="font-semibold underline underline-offset-2">
                {checking ? 'Checking…' : 'Check if it saved'}
              </button>
            )}
            {checksPayment && goOn && !checking && (
              <button type="button" onClick={goOnUnchecked} className="font-semibold underline underline-offset-2">Go on without the check</button>
            )}
            {LIST_FOR_SAVE[cfg.save] ? (
              <button type="button" onClick={() => navigate(LIST_FOR_SAVE[cfg.save][0])} className="font-semibold underline underline-offset-2">Open {LIST_FOR_SAVE[cfg.save][1]}</button>
            ) : 'Check the list.'}
          </span>
        )}
        {checkNote && !unsure && (
          <span role="status" className="text-[12.5px] text-amber-text">{checkNote}</span>
        )}
        {showMissing && (
          <span role="status" className="inline-flex items-center gap-2 text-[12.5px] text-bad-text">
            <AlertCircle size={15} /> {missingWords}
          </span>
        )}
        <Button variant="secondary" onClick={goBack}>Cancel</Button>
        {/* Looks disabled until the document is complete, but still answers a
            press: it then says what is missing instead of doing nothing. */}
        {/* After a save that may have gone through, Save again could make a
            second document: the failure offers the list to check instead. */}
        <Button aria-disabled={!canSave} disabled={saving || unsure} onClick={handleSave}
          className={!canSave && !saving ? 'opacity-40' : undefined}>
          {saving ? 'Saving…' : onlyOn ? 'Create invoice' : `Save ${cfg.label.toLowerCase()}`}
        </Button>
      </div>

      {dupSource && (
        <div className="m-rise mb-3.5 flex flex-wrap items-center gap-2 rounded-xl border border-line bg-tile px-3.5 py-2.5 text-[13px] text-body">
          <Copy size={16} className="shrink-0 text-ink-2" />
          <span className="min-w-0 flex-1">
            Copied from <b className="font-semibold text-ink">{dupSource.number || 'an invoice'}</b>
            {dupSource.date ? ` · ${formatShortDateTime(dupSource.date)}` : ''}{dupSource.clientName ? ` · ${dupSource.clientName}` : ''}.
            {' '}Items, prices and client are filled in. Date is today; the new number is given on save. Payments are not copied.
          </span>
          {dupSource.id && (
            <button type="button" onClick={() => navigate(`/invoices/${encodeURIComponent(dupSource.id)}`)}
              className="font-tight text-[13px] font-semibold text-amber-text hover:underline underline-offset-4">
              Open {dupSource.number || 'invoice'}
            </button>
          )}
        </div>
      )}

      {/* Doc-type switch */}
      <div role="group" aria-label="Document type" className={`m-rise ${docType === 'SALES_INVOICE' ? 'mb-3' : 'mb-4'} flex flex-wrap gap-1.5`} style={{ '--i': 1 }}>
        {Object.entries(DOC_TYPES).map(([k, d]) => (
          <button key={k} type="button" aria-pressed={docType === k} onClick={() => {
              if (k !== docType) forgetTry();
              setDocType(k); setTried(false);
              // A party typed for an invoice only is not one of the shop's
              // clients: on any other document it would save as walk-in (a
              // sales invoice with no invoice). Pick a client again.
              if (party?.manual && !(k === 'SALES_INVOICE' && invoiceOnly)) setParty(null);
            }}
            className={`m-press whitespace-nowrap rounded-pill px-3.5 py-[7px] font-tight text-[13px] font-semibold ${
              docType === k ? 'bg-ink text-white' : 'text-ink-2 shadow-[inset_0_0_0_1px_var(--color-line)] hover:bg-tile'
            }`}>{d.label}</button>
        ))}
      </div>

      {/* Invoice only switch (approved drawing, board 1 and 2): Sales invoice only. */}
      {docType === 'SALES_INVOICE' && (
        <div className={`m-rise mb-4 flex max-w-[760px] items-center gap-3.5 rounded-[14px] px-4 py-3 ${
          onlyOn ? 'border-[1.5px] border-ink bg-surface' : 'border border-line bg-tile'}`} style={{ '--i': 1 }}>
          <Switch id="invoice-only" checked={onlyOn} label="Invoice only" onChange={(v) => {
            if (v !== invoiceOnly) forgetTry();
            setInvoiceOnly(v); setTried(false);
            // Back to a real sale: a typed customer is not a client. Items stay.
            if (!v && party?.manual) setParty(null);
          }} />
          <label htmlFor="invoice-only" className="min-w-0 cursor-pointer">
            <b className="block font-tight text-[14px] font-semibold text-ink">Invoice only</b>
            <span className={`text-[12.5px] ${onlyOn ? 'font-medium text-ink-2' : 'text-body'}`}>
              {onlyOn ? 'Stock and payments will not change.' : 'Make and print the invoice without changing stock or payments.'}
            </span>
          </label>
        </div>
      )}

      <div className="flex flex-col gap-4">
        {/* Party + meta */}
        <div className="m-rise grid gap-4 md:grid-cols-2" style={{ '--i': 2 }}>
          <PartyPicker label={cfg.party} party={party} clients={clients} onChange={setParty} manual={cfg.manual} invalid={showMissing && missingParty}
            hint={onlyOn ? 'Needed for an invoice' : undefined} />

          <div className="grid grid-cols-2 content-start gap-x-4 gap-y-3 rounded-[14px] border border-line bg-surface px-5 py-[18px]">
            <Field label={`${partyMeta} no.`} muted
              value={cfg.save === 'invoice' && (isElectron() || localFirstEnabled()) ? 'Given when it syncs' : 'Given on save'} />
            <label className="block">
              <span className="block font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">Date</span>
              <Input type="date" value={date} {...dateBounds()} onChange={(e) => setDate(e.target.value)} className="mt-[3px] h-8" aria-label="Date" />
            </label>
            <Field label="Place of supply" value={party?.state || businessState || '—'} />
            <Field label="Type" value={cfg.gst ? 'GST document' : 'Non-GST'} />
          </div>
        </div>

        {/* Item grid */}
        {!cfg.noItems && (
          <div className="m-rise" style={{ '--i': 3 }}>
            <DocItemGrid lines={lines} products={products} gstOn={cfg.gst} onAdd={addLine} onPatch={patchLine} onRemove={removeLine} manual={cfg.manual} onAddBlank={addBlankLine} />
          </div>
        )}

        {/* Payment In — amount card (no line items) */}
        {cfg.noItems && (
          <div className="m-rise max-w-[440px] rounded-[14px] border border-line bg-surface px-5 py-[18px]" style={{ '--i': 3 }}>
            <label htmlFor="pay-in-amt" className="mb-1.5 block font-tight text-[12.5px] font-semibold text-ink-2">Amount received</label>
            <div className="flex h-[52px] items-center gap-2 rounded-xl px-4 shadow-[inset_0_0_0_1px_var(--color-line)] focus-within:shadow-[inset_0_0_0_2px_var(--color-ink)]">
              <span className="font-tight text-[20px] font-semibold text-mute">₹</span>
              <input id="pay-in-amt" type="number" value={payAmount} onChange={(e) => setPayAmount(e.target.value)} placeholder="0.00"
                className="w-full bg-transparent font-tight text-[26px] font-semibold tracking-[-0.02em] tabular-nums text-ink outline-none placeholder:text-faint" />
            </div>
            <span className="mt-3.5 mb-1.5 block font-tight text-[12.5px] font-semibold text-ink-2">Paid by</span>
            <Seg value={payMethod} onChange={setPayMethod} ariaLabel="Paid by"
              options={[['CASH', 'Cash'], ['BANK', 'Bank'], ['UPI', 'UPI']]} />
            <p className="mt-3 text-[12px] text-mute">Goes on the party's oldest open bill first, then their next open bills. Anything left is kept as an advance.</p>
          </div>
        )}

        {/* Footer: notes + terms, totals */}
        {!cfg.noItems && (
        <div className="m-rise grid items-start gap-4 md:grid-cols-[minmax(0,1fr)_360px]" style={{ '--i': 4 }}>
          <div className="rounded-[14px] border border-line bg-surface px-5 py-[18px]">
            <label htmlFor="doc-notes" className="mb-1.5 block font-tight text-[12.5px] font-semibold text-ink-2">Notes</label>
            <textarea id="doc-notes" value={notes} onChange={(e) => setNotes(e.target.value)} rows={2} placeholder="Notes for the customer"
              className="min-h-[64px] w-full resize-none rounded-[10px] px-3 py-[9px] text-[13.5px] text-ink shadow-[inset_0_0_0_1px_var(--color-line)] outline-none placeholder:text-mute focus:shadow-[inset_0_0_0_2px_var(--color-ink)]" />
            <span className="mt-3.5 block font-tight text-[12.5px] font-semibold text-ink-2">Terms</span>
            <p className="mt-1 text-[12.5px] leading-relaxed text-body">
              Goods once sold are not taken back. Disputes subject to local jurisdiction.
            </p>
          </div>
          <TotalsPanel gst={gst} gstOn={cfg.gst} interstate={interstate} showPayment={cfg.save === 'invoice'}
            markPaid={markPaid} setMarkPaid={setMarkPaid} payMethod={payMethod} setPayMethod={setPayMethod}
            charges={charges} setCharges={setCharges} billDiscount={billDiscount} setBillDiscount={setBillDiscount}
            received={received} setReceived={setReceived}
            taxMode={docTaxMode} setTaxMode={setTaxMode} taxModeLocked={taxModeLocked}
            taxModeHint={onlyOn
              ? 'Set by your GST settings.'
              : taxModeLocked
                ? 'Set by your GST settings; a sales invoice is taxed when it is saved.'
                : undefined}
            note={onlyOn ? undefined : totalsNote(docType, party)}
            footer={onlyOn ? (
              <div role="note" className="mt-3 rounded-xl border border-dashed border-faint px-3.5 py-3 text-[12.5px] text-body">
                <b className="block font-tight text-[13px] font-semibold text-ink">No payment is kept on this invoice</b>
                Nothing goes to the cash book or to {party?.name && !partyMissing ? `${party.name}'s` : "the customer's"} balance. Stock stays as it is.
              </div>
            ) : null} />
        </div>
        )}
      </div>

      {/* Invoice only, created (approved drawing, board 3): the saved bill on
          the shop's invoice layout, Print first, Share on WhatsApp beside it.
          The template is its own full-screen viewer. */}
      {printBill && (
        <InvoiceTemplate
          invoice={printBill}
          businessProfile={businessProfile}
          client={invoiceOnlyClient(printBill)}
          title="Invoice created"
          subtitle={`Invoice only · ${printBill.invoice_number} · ${printBill.client_name} · Stock not changed · No payment recorded`}
          printLabel="Print"
          onPrint={() => window.print()}
          onShare={() => shareToWhatsApp(printBill, invoiceOnlyClient(printBill), businessProfile)}
          onClose={() => { setPrintBill(null); navigate('/invoices'); }}
        />
      )}

      {failure && (
        <SaveToast title={failure.title} detail={failure.detail} onClose={() => setFailure(null)}
          action={failure.maySaved && failure.list ? { label: `Open ${failure.list[1]}`, onClick: () => navigate(failure.list[0]) } : null} />
      )}
    </div>
  );
};

export default CreateDocument;
