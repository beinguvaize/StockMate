import React, { useState, useMemo, useRef } from 'react';
import { formatCurrency } from '../../../lib/utils';
import { dateBounds, dateProblem } from '../../../lib/billDate';
import { priceCheck } from '../lib/priceCheck';
import { billEditFigures, linesBeforePay } from '../lib/billEditPayment';
import { asIfSent } from '../../../lib/waitingSupplierPayments';
import PriceCheckDialog from './PriceCheckDialog';
import { useFocusAfterDialog } from '../lib/useFocusAfterDialog';
import { AlertTriangle, ArrowLeft, Plus, X, Wand2 } from 'lucide-react';
import { Button } from '../../../components/ui/button';
import { Eyebrow } from '../../../components/ui/FigureStrip';
import { lbl, hint, field, fieldSm } from '../lib/ui';
import { computePurchaseLineTax, purchaseTaxParams, productRate } from '../../../lib/purchaseLineTax';
import { shadowPurchase } from '../../../lib/rustcore/purchaseShadow';
import { gstFieldsShown, buildPurchaseBill, withLinesAsSaved, roundOffError, lineCaption } from '../../../lib/purchaseGstBill';
import { billMissingGst, lineHasGst } from '../../../lib/bills';
import { SupplierGstinLine, PricesBasisToggle, GstRateSelect, GstCheckBlock, SavedGstSettingsNote, NewBadge } from './PurchaseGstParts';

/**
 * Edit a whole bill: the header once, every line beneath it (board wpgst-05).
 *
 * A bill is several `purchases` rows, and date / supplier / payment type belong
 * to all of them. Everything is saved by one RPC in one transaction, which
 * refuses a partial payload, so this form always submits every line, including
 * untouched ones. Used for EVERY purchase bill, one line or ten.
 *
 * The product on a line can be changed. resync_purchase_batch refuses it once
 * units have been sold, naming how many; that message reaches the user through
 * the save.
 *
 * GST: each line shows its saved rate and sends its tax again, worked out by
 * the same rule as entry. Once the server keeps totals with GST (billGst,
 * 20270163) the bill also has the "Prices on the bill are" choice: a bill
 * saved with no GST starts on With GST, because its saved amounts are what
 * the supplier billed, so adding rates takes the GST out and the total stays.
 * Each line is then sent as what is owed with the choice and the round off;
 * the server works the stock cost out itself.
 *
 * A saved line with GST but no such choice (older apps) goes out as it is saved
 * for as long as nothing about it is changed: its total, GST and stock cost stay.
 */
const rateText = (r) => (r === null || r === undefined || r === '' ? '' : String(r));
const PAY_TYPES = ['CASH', 'CREDIT', 'BANK', 'UPI'];
const PAY_LABEL = { CASH: 'Cash', CREDIT: 'Credit', BANK: 'Bank', UPI: 'UPI' };
const num = (v) => Number(v) || 0;
const r2 = (n) => Math.round(num(n) * 100) / 100;

/** The way a saved line's amount was typed; for one saved without the choice, only when its total clearly holds the GST. */
const savedWithGst = (l) => {
  if (typeof l.prices_include_gst === 'boolean') return l.prices_include_gst;
  const tax = num(l.cgst_amount) + num(l.sgst_amount) + num(l.igst_amount);
  if (l.taxable_amount == null || !(tax > 0)) return null;
  return r2(num(l.taxable_amount) + tax) === r2(num(l.total_amount) - num(l.round_off)) ? true : null;
};

/** The bill's starting price choice and how each saved line is shown. */
export function editStartState(billLines = [], _business = {}, serverReady = true) {
  const saved = billLines.find((l) => typeof l.prices_include_gst === 'boolean');
  const anyGst = billLines.some(lineHasGst);
  // Lines of both ways on one bill: all are shown with GST. That way gives every
  // line back to the paisa; before GST cannot (18% on 0.03 is one such line).
  const ways = serverReady ? billLines.map(savedWithGst) : [];
  const mixed = ways.includes(true) && ways.includes(false);
  let basis;
  if (mixed) basis = true;
  else if (saved) basis = saved.prices_include_gst;
  else basis = true; // saved amounts are the bill total
  const roundOff = r2(billLines.reduce((s, l) => s + num(l.round_off), 0));
  const shown = (l) => {
    // What the person typed: before GST it is the taxable value; with GST it
    // is what was owed, less any round off carried on the line.
    if (!serverReady) return String(l.total_amount ?? '');
    if (!mixed && typeof l.prices_include_gst === 'boolean' && !l.prices_include_gst && l.taxable_amount != null) {
      return String(r2(l.taxable_amount));
    }
    return String(r2(num(l.total_amount) - num(l.round_off)));
  };
  return { basis, roundOff: roundOff ? String(roundOff) : '', shown, savedNoGst: !anyGst };
}

// waitsOn: line id -> what a payment made on this computer covers already; refused: why nothing can be paid now
// (lib/waitingSupplierPayments).
const NO_WAITS = new Map();
const BillEditForm = ({ bill, suppliers = [], products = [], productNameById = {},
                       purchases = [], onSave, onCancel, saving, taxEnabled = false, billGst = false,
                       business = null, noProfile = false, savedCopy = false, onSaveSupplierGstin = null, waitsOn = NO_WAITS, refused = null, title = 'Edit bill', subtitle = '' }) => {
  // A shop known to be without GST when the bill is opened: its lines go out with their
  // saved totals and nothing about GST or round-off, so the server keeps what they have.
  // So does one read and found to have no profile row (noProfile). One that is not read
  // yet (no id) does not count.
  const [noGst] = useState(() => noProfile || (!!business?.id && !gstFieldsShown(business)));
  const gstOn = !noGst && taxEnabled && gstFieldsShown(business);
  const serverReady = billGst === true;
  const start = useMemo(() => editStartState(bill.lines || [], business || {}, serverReady && !noGst),
    // the start state is read once per opened bill
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [bill]);
  const [pricesIncludeGst, setPricesIncludeGst] = useState(start.basis);
  const [roundOff, setRoundOff] = useState(start.roundOff);
  const [date, setDate]         = useState(bill.date || '');
  const [supplierId, setSupId]  = useState(bill.supplier_id || '');
  const [payType, setPayType]   = useState((bill.payment_type || 'CASH').toUpperCase());
  const [billNo, setBillNo]     = useState(bill.bill_no || '');
  // Money handed over now, recorded as a real payment rather than written onto
  // paid_amount (the payment row is the other half of that pair).
  const [paidNow, setPaidNow]   = useState('');
  const paidSeen = useRef(null);   // "Already paid" as it stood when the amount was typed
  const [lines, setLines]       = useState(() => (bill.lines || []).map(l => ({
    id: l.id,
    linked_product_id: l.linked_product_id,
    quantity: String(l.quantity ?? ''),
    total_amount: start.shown(l),
    notes: l.notes || '',
    tax_rate: rateText(l.tax_rate),
    hadRoundOff: num(l.round_off) !== 0,
  })));
  const noGstAtOpen = billMissingGst(bill.lines || []);

  // Keyed by id for the bill's lines; an added line keeps its local key, also
  // once it is saved. The ABSENCE of an id is what tells the save handler this
  // line has to be inserted. sent: how the last Save left it, see `save`.
  const keyOf = (l) => l.__key || l.id;
  const setLine = (key, fieldName, value) =>
    setLines(prev => prev.map(l => {
      if (keyOf(l) !== key) return l;
      const next = { ...l, [fieldName]: value };
      // A NEW line takes its product's rate until one is typed. A saved line
      // keeps the rate it was saved with.
      if (fieldName === 'linked_product_id' && !l.id && !l.taxTouched) {
        next.tax_rate = rateText(productRate(products.find(p2 => p2.id === value)));
      }
      if (fieldName === 'tax_rate') next.taxTouched = true;
      const q = parseFloat(next.quantity);
      if (fieldName === 'unit_price' && q > 0 && value !== '') next.total_amount = (q * parseFloat(value)).toFixed(2);
      return next;
    }));

  // "Fill rates from products": blank rates only; a rate already there was
  // typed from the paper bill or saved with it.
  const blankRates = lines.filter((l) => l.tax_rate === '' && productRate(products.find((p) => p.id === l.linked_product_id)) !== null);
  const fillRates = () => setLines((prev) => prev.map((l) => {
    if (l.tax_rate !== '') return l;
    const r = productRate(products.find((p) => p.id === l.linked_product_id));
    return r === null ? l : { ...l, tax_rate: String(r), taxTouched: true, filled: true };
  }));

  const addLine = () => setLines(prev => [...prev, {
    id: null,
    __key: `new-${Date.now()}-${prev.length}`,
    linked_product_id: products[0]?.id || '',
    quantity: '',
    total_amount: '',
    notes: '',
    tax_rate: rateText(productRate(products[0])),
  }]);
  const dropNewLine = (key) => setLines(prev => prev.filter(l => keyOf(l) !== key));

  const supplierGstin = suppliers.find(s2 => s2.id === supplierId)?.gstin || '';
  const supplierRow = suppliers.find(s2 => s2.id === supplierId) || null;
  const basis = serverReady ? pricesIncludeGst : undefined;
  const lineTax = (l) => computePurchaseLineTax({
    amount: parseFloat(l.total_amount) || 0, rate: gstOn ? l.tax_rate : null, business: business || {}, supplierGstin, inclusive: basis,
  });
  const billFor = (ls, ro = roundOff) => buildPurchaseBill({
    lines: ls.map((l) => ({ amount: parseFloat(l.total_amount) || 0, rate: gstOn ? l.tax_rate : null })),
    business: business || {}, supplierGstin, pricesIncludeGst, roundOff: gstOn ? ro : 0,
    serverReady, taxColumns: taxEnabled,
  });
  // Lines that go out as they are saved: see the note at the top.
  const [gstinAtOpen] = useState(supplierGstin);
  // A rate, or some GST: a zero beside no rate is a line without GST.
  const holdsGst = (row) => row.tax_rate != null || num(row.cgst_amount) + num(row.sgst_amount) + num(row.igst_amount) > 0;
  const asSaved = (ls) => {
    if (!serverReady || !gstOn) return ls.map(() => null);
    const same = pricesIncludeGst === start.basis && supplierId === bill.supplier_id && supplierGstin === gstinAtOpen;
    const rows = ls.map((l) => {
      const row = same && l.id ? (bill.lines || []).find((x) => x.id === l.id) : null;
      return row && typeof row.prices_include_gst !== 'boolean' && holdsGst(row) && row.linked_product_id === l.linked_product_id
        && num(row.quantity) === num(l.quantity) && num(start.shown(row)) === num(l.total_amount) && rateText(row.tax_rate) === l.tax_rate ? row : null;
    });
    // A round-off that was changed needs a line to go on: the last one with an amount, as always.
    if (num(roundOff) !== num(start.roundOff) && !ls.some((l, i) => !rows[i] && num(l.total_amount) > 0)) {
      const last = ls.reduce((k, l, i) => (num(l.total_amount) > 0 ? i : k), -1);
      if (last >= 0) rows[last] = null;
    }
    // The other lines carry the rest of it. More than a round-off can be: all are worked out again.
    return roundOffError(restOfRoundOff(rows)) ? ls.map(() => null) : rows;
  };
  const restOfRoundOff = (rows) => r2(num(roundOff) - rows.reduce((s, row) => s + num(row?.round_off), 0));
  const billOf = (ls) => {
    const rows = asSaved(ls);
    if (!rows.some(Boolean)) return billFor(ls);
    return withLinesAsSaved(billFor(ls.filter((_l, i) => !rows[i]), restOfRoundOff(rows)), rows);
  };
  const built = useMemo(() => billOf(lines),
    // eslint-disable-next-line react-hooks/exhaustive-deps
    [lines, supplierId, supplierGstin, business, pricesIncludeGst, roundOff, gstOn, serverReady, taxEnabled]);
  const total = built.billTotal;
  const roundOffMsg = gstOn && serverReady ? roundOffError(roundOff) : null;

  const originalTotal = (bill.lines || []).reduce((s, l) => s + (Number(l.total_amount) || 0), 0);
  const delta = total - originalTotal;

  // The same lines and the same rule the page pays by.
  const linesNow = lines.map((l, i) => ({ id: l.id, total_amount: built.lines[i]?.params.p_total_amount }));
  const linesPaid = linesBeforePay(bill.lines, purchases, payType);
  const { paid: alreadyPaid, due: dueOnServer } = billEditFigures(linesNow, linesPaid);
  const { due: stillDue } = billEditFigures(linesNow, asIfSent(linesPaid, waitsOn));
  const covered = Math.round((dueOnServer - stillDue) * 100) / 100;
  const payNum = parseFloat(paidNow) || 0;
  const isCredit = ['CREDIT', 'UDHAAR', 'POST-CAPITAL'].includes(payType);
  const payTooMuch = payNum > stillDue + 0.005;

  const invalid = lines.some(l => !(parseFloat(l.quantity) > 0) || !(parseFloat(l.total_amount) >= 0)
      || !l.linked_product_id)
    || !date || !supplierId || payTooMuch || !!roundOffMsg;

  const [priceFlags, setPriceFlags] = useState(null);
  const formRef = useRef(null);
  const focusAmount = useFocusAfterDialog((key) => formRef.current?.querySelector(`[data-line-total="${key}"]`));

  // What one unit will cost in stock (the server's rule, mirrored).
  const costLine = (l, i) => ({ ...l, total_amount: String(built.lines[i]?.stockAmount ?? l.total_amount) });
  const touchedLines = () => {
    const before = new Map((bill.lines || []).map(l => [l.id, l]));
    return lines.map((l, i) => ({ l, i })).filter(({ l }) => {
      const was = l.id && before.get(l.id);
      return !was || was.linked_product_id !== l.linked_product_id
        || Math.abs((Number(was.quantity) || 0) - (parseFloat(l.quantity) || 0)) > 1e-9
        || Math.abs(num(start.shown(was)) - (parseFloat(l.total_amount) || 0)) > 0.005;
    }).map(({ l, i }) => ({ ...costLine(l, i), key: keyOf(l) }));
  };

  const submit = (e) => {
    e.preventDefault();
    if (invalid || saving) return;
    const badDate = dateProblem(date);
    if (badDate) { alert(badDate); return; }
    const flagged = priceCheck(touchedLines(), purchases, products);
    if (flagged.length) { setPriceFlags(flagged); return; }
    save();
  };

  const save = async () => {
    setPriceFlags(null);
    const b = billFor(lines);
    shadowPurchase(business?.tenant_id, { lines, gstOn, pricesIncludeGst, roundOff, serverReady }, b);
    const goesOut = billOf(lines);
    const anyRoundOffBefore = lines.some((l) => l.hadRoundOff);
    const res = await onSave({
      billId: bill.bill_id || bill.id,
      supplierId, paymentType: payType, date, billNo,
      paidNow: isCredit && payNum > 0 ? payNum : 0,
      paidSeen: paidSeen.current,
      lines: lines.map((l, i) => {
        const x = goesOut.lines[i];
        const qty = parseFloat(l.quantity) || 0;
        // No cost, no GST and no choice: the server leaves what the line has.
        if (x.asSaved) {
          return { id: l.id, key: keyOf(l), sent: l.sent, linked_product_id: l.linked_product_id, quantity: qty, total_amount: x.params.p_total_amount, unit_cost: null, notes: l.notes };
        }
        return {
          // null on an added line: saved lines go through edit_purchase_bill,
          // new ones are inserted the way any purchase is.
          id: l.id || null,
          key: keyOf(l),
          // unanswered, or saved but not on the bill yet: settled first
          sent: l.sent,
          linked_product_id: l.linked_product_id,
          quantity: qty,
          total_amount: x.params.p_total_amount,
          // The stock cost per unit, by the server's rule. A regular shop's
          // taxed line is re-costed by the server from the taxable value and
          // this is ignored; for every other line it is what it always was.
          unit_cost: qty > 0 ? x.stockAmount / qty : 0,
          notes: l.notes,
          taxParams: gstOn ? purchaseTaxParams(x.tax) : undefined,
          // 20270163 keys; usePurchases drops them on an older server.
          ...(serverReady && gstOn ? { prices_include_gst: !!pricesIncludeGst } : {}),
          ...(serverReady && !noGst && (x.params.p_round_off || (anyRoundOffBefore && l.id))
            ? { round_off: x.params.p_round_off || 0 } : {}),
          billGst: serverReady ? { p_prices_include_gst: x.params.p_prices_include_gst, p_round_off: x.params.p_round_off } : undefined,
        };
      }),
    });
    // The bill was not finished: an added line that is saved is a line of the
    // bill from now on, one without a clear answer goes out again as it was.
    const said = new Map((res?.lines || []).map((r) => [r.key, r]));
    if (said.size) {
      setLines((prev) => prev.map((l) => {
        const r = said.get(keyOf(l));
        if (!r) return l;
        if (r.state === 'refused') return { ...l, sent: undefined };
        if (r.state === 'unsure') return { ...l, sent: r };
        return { ...l, id: r.payload.id, sent: r.state === 'apart' ? r : undefined, hadRoundOff: num(r.payload.billGst?.p_round_off) !== 0 };
      }));
    }
  };

  const card = 'rounded-[14px] border border-line bg-surface px-5 py-[18px]';
  const stepNo = (n) => (
    <span className="mr-2 inline-grid h-[22px] w-[22px] shrink-0 place-items-center rounded-full bg-ink font-tight text-[12px] font-semibold text-white">{n}</span>
  );
  const sub = 'mt-1 block pl-0.5 text-[11.5px] leading-[1.35] text-mute';
  const cols = gstOn
    ? 'grid-cols-[minmax(0,1fr)_70px_96px_84px_112px_26px]'
    : 'grid-cols-[minmax(0,1fr)_84px_100px_110px_26px]';
  const savedDay = (bill.lines || []).map((l) => String(l.created_at || l.date || '').slice(0, 10)).filter(Boolean).sort()[0];
  const dayLabel = (d) => {
    const [y, m, dd] = String(d || '').split('-').map(Number);
    return y ? new Date(Date.UTC(y, m - 1, dd)).toLocaleDateString('en-IN', { day: 'numeric', month: 'short', timeZone: 'UTC' }) : '';
  };

  return (
    <>
      <div className="mb-[18px] flex flex-wrap items-center gap-3.5">
        <button type="button" onClick={onCancel} disabled={saving}
          className="m-press inline-flex items-center gap-1.5 font-tight text-[13px] font-semibold text-body hover:text-ink">
          <ArrowLeft size={15} /> Bills
        </button>
        <h3 className="font-tight text-[20px] font-semibold tracking-[-0.02em]">{title}</h3>
        {subtitle && <span className="text-[12px] text-mute">{subtitle}</span>}
      </div>

      {savedCopy && <SavedGstSettingsNote />}
      {gstOn && noGstAtOpen && (
        <div data-testid="edit-no-gst-banner" className="mb-3 flex items-start gap-2.5 rounded-xl bg-[#FFF6DD] px-3.5 py-[11px] text-[13px] leading-[1.45] text-[#8A5A00]">
          <AlertTriangle size={14} strokeWidth={2.4} className="mt-0.5 shrink-0" />
          <span>
            <b className="font-tight text-[13.5px] font-semibold">No GST recorded on this bill.</b>{' '}
            So no credit is counted for it in GSTR-3B. Add the GST % on each line as printed on the supplier&apos;s bill
            {serverReady && pricesIncludeGst ? `; the bill total stays ${formatCurrency(originalTotal)}.` : '.'}
          </span>
        </div>
      )}

      <form ref={formRef} onSubmit={submit} className="grid items-start gap-5 lg:grid-cols-[minmax(0,1fr)_284px]">
        <div className="min-w-0">
          {/* ── 1 Details: applies to every line, which is the whole point ── */}
          <div className={card}>
            <h3 className="flex items-center font-tight text-[15px] font-semibold">{stepNo(1)}Details</h3>
            <div className="mt-3.5 grid grid-cols-1 gap-3 sm:grid-cols-[1.3fr_1fr_1fr]">
              <div>
                <label htmlFor="be-supplier" className={lbl}>Supplier <span aria-hidden="true">*</span></label>
                <select id="be-supplier" className={field} value={supplierId} onChange={e => setSupId(e.target.value)}>
                  {suppliers.map(s => <option key={s.id} value={s.id}>{s.name}</option>)}
                </select>
                {gstOn && supplierRow && (
                  <SupplierGstinLine supplier={supplierRow} business={business} onSave={onSaveSupplierGstin} />
                )}
              </div>
              <div>
                <label htmlFor="be-billno" className={lbl}>Supplier bill no.</label>
                <input id="be-billno" className={field} value={billNo} placeholder="optional"
                  onChange={e => setBillNo(e.target.value)} />
                <span className={hint}>As printed. Used to match GSTR-2B</span>
              </div>
              <div>
                <label htmlFor="be-date" className={lbl}>Bill date <span aria-hidden="true">*</span></label>
                <input id="be-date" type="date" className={field} value={date} {...dateBounds()} onChange={e => setDate(e.target.value)} />
              </div>
              <div>
                <label htmlFor="be-paytype" className={lbl}>Payment type</label>
                <select id="be-paytype" className={field} value={payType} onChange={e => setPayType(e.target.value)}>
                  {!PAY_TYPES.includes(payType) && <option value={payType}>{payType}</option>}
                  {PAY_TYPES.map(t => <option key={t} value={t}>{PAY_LABEL[t]}</option>)}
                </select>
              </div>
              {gstOn && serverReady && (
                <div className="sm:col-span-2">
                  <PricesBasisToggle value={pricesIncludeGst} onChange={setPricesIncludeGst} savedNoGst={start.savedNoGst} />
                </div>
              )}
            </div>
            <p className="mt-2 text-[12px] text-mute">
              These apply to all {lines.length} line{lines.length === 1 ? '' : 's'}; that is what makes this one bill.
            </p>
          </div>

          {/* ── 2 Items ─────────────────────────────────────────────────── */}
          <div className={`${card} mt-4`}>
            <div className="flex flex-wrap items-center gap-x-3 gap-y-1">
              <h3 className="flex items-center font-tight text-[15px] font-semibold">{stepNo(2)}Items</h3>
              <span className="text-[12px] text-mute">Enter either price each or line total; the other is worked out from the quantity.</span>
            </div>

            {gstOn && blankRates.length > 0 && (
              <div className="mt-3 flex flex-wrap items-center gap-3 rounded-xl bg-tile px-3.5 py-2.5">
                <span className="min-w-0 flex-1 text-[12.5px] leading-snug text-body">
                  Type each rate from the paper bill, or start from the rates saved on the products and correct any that differ.
                </span>
                <Button type="button" variant="secondary" className="!flex-none" onClick={fillRates}>
                  <Wand2 size={14} /> Fill rates from products<NewBadge />
                </Button>
              </div>
            )}

            <div className="overflow-x-auto">
              <div className="min-w-[560px]">
                <div className={`grid ${cols} mt-1.5 items-center gap-1.5 border-b border-line pb-2 pt-3`}>
                  <span className="font-tight text-[12px] font-semibold text-mute">Product</span>
                  <span className="text-right font-tight text-[12px] font-semibold text-mute">Quantity</span>
                  <span className="text-right font-tight text-[12px] font-semibold text-mute">Price each</span>
                  {gstOn && <span className="font-tight text-[12px] font-semibold text-mute">GST %<NewBadge /></span>}
                  <span className="text-right font-tight text-[12px] font-semibold text-mute">Line total</span>
                  <span />
                </div>
                {lines.map((l, i) => {
                  const kept = built.lines[i]?.asSaved ? built.lines[i] : null;
                  const t = kept?.tax || lineTax(l);
                  const notInTotal = kept && r2(kept.tax.taxable + kept.tax.tax) !== kept.owed;
                  const q = parseFloat(l.quantity);
                  const amt = parseFloat(l.total_amount);
                  const each = q > 0 && amt >= 0 ? (amt / q).toFixed(2) : '';
                  return (
                    <div key={keyOf(l)} className={`grid ${cols} items-start gap-1.5 border-b border-sep py-2.5 ${
                      l.id ? '' : '-mx-2.5 rounded-[10px] border-b-transparent bg-[#FFF9F0] px-2.5'}`}>
                      <div className="min-w-0">
                        <select value={l.linked_product_id || ''} aria-label="Product"
                          onChange={e => setLine(keyOf(l), 'linked_product_id', e.target.value)}
                          className={`${fieldSm} truncate`}>
                          {!products.some(p2 => p2.id === l.linked_product_id) && (
                            <option value={l.linked_product_id}>{productNameById[l.linked_product_id] || 'Product'}</option>
                          )}
                          {products.map(p2 => <option key={p2.id} value={p2.id}>{p2.name}</option>)}
                        </select>
                        <span className={sub} data-testid="line-state">{l.sent ? (l.id ? 'Saved, not on this bill yet. Press Save again' : 'Not confirmed. Press Save again') : l.id && l.__key ? 'Saved' : l.id ? (savedDay ? `Saved ${dayLabel(savedDay)}` : 'Saved') : 'New line'}</span>
                      </div>
                      <input type="number" step="any" min="0" value={l.quantity} aria-label="Quantity"
                        onChange={e => setLine(keyOf(l), 'quantity', e.target.value)}
                        className={`${fieldSm} text-right`} />
                      <input type="number" step="0.01" min="0" value={each} aria-label="Price each"
                        onChange={e => setLine(keyOf(l), 'unit_price', e.target.value)}
                        className={`${fieldSm} text-right`} />
                      {gstOn && (
                        <GstRateSelect value={l.tax_rate} fromProduct={!!l.filled}
                          onChange={(v) => setLine(keyOf(l), 'tax_rate', v)} />
                      )}
                      <div>
                        <input type="number" step="0.01" min="0" value={l.total_amount}
                          aria-label="Line total" data-line-total={keyOf(l)}
                          onChange={e => setLine(keyOf(l), 'total_amount', e.target.value)}
                          className={`${fieldSm} text-right`} />
                        {gstOn && amt > 0 && (
                          <span data-testid="line-gst" className={`${sub} !mt-px !pr-0.5 text-right whitespace-nowrap tabular-nums ${t.recorded ? '' : '!text-amber-text'}`}>
                            {notInTotal ? `GST ${formatCurrency(t.tax)}` : lineCaption(t)}
                          </span>
                        )}
                      </div>
                      {l.id || l.sent ? <span /> : (
                        <button type="button" onClick={() => dropNewLine(keyOf(l))} aria-label="Remove this new line"
                          className="m-press grid h-[34px] w-[26px] place-items-center rounded-[9px] text-mute hover:bg-well hover:text-bad-text">
                          <X size={14} />
                        </button>
                      )}
                      {notInTotal && (
                        <span data-testid="line-as-saved" className="col-span-full text-[11.5px] leading-[1.35] text-mute">
                          The GST saved on this line is not part of its total. The line stays as it is saved unless you change it.
                        </span>
                      )}
                    </div>
                  );
                })}
              </div>
            </div>

            <div className="flex items-center justify-between pt-3">
              <button type="button" onClick={addLine}
                className="inline-flex items-center gap-1.5 font-tight text-[13px] font-semibold text-amber-text hover:underline underline-offset-2">
                <Plus size={14} /> Add another product
              </button>
              <span className="text-[12px] text-mute">Saved lines are removed from the bill&apos;s own menu</span>
            </div>
          </div>
        </div>

        {/* ── Total ─────────────────────────────────────────────────────── */}
        <aside className={`${card} lg:sticky lg:top-3`}>
          <Eyebrow>{gstOn ? 'Bill total, with GST' : 'Bill total'}</Eyebrow>
          <div className="mb-0.5 mt-1.5 font-tight text-[32px] font-semibold leading-[1.05] tracking-[-0.03em] tabular-nums">
            {formatCurrency(total)}
          </div>
          <span className="text-[12px] text-mute">
            {lines.length} product{lines.length === 1 ? '' : 's'}{supplierRow ? ` from ${supplierRow.name}` : ''}
          </span>
          {Math.abs(delta) > 0.005 && (
            <div className="mt-2.5 flex items-start gap-2 rounded-xl bg-amber-soft px-3 py-2.5 text-[12.5px] leading-snug text-amber-text">
              <AlertTriangle size={15} className="mt-px shrink-0" />
              <span>{delta > 0 ? '+' : '−'}{formatCurrency(Math.abs(delta))} on the saved bill, so what is owed to the supplier moves with it.</span>
            </div>
          )}

          {gstOn && (
            <GstCheckBlock bill={built} supplierHasGstin={!!built.supplier.valid} creditLabel="Credit counted"
              roundOff={serverReady ? roundOff : null} onRoundOff={setRoundOff} roundOffMsg={roundOffMsg} />
          )}

          {/* Part payment. Only for credit terms: a cash or bank bill is paid
              in full at entry. */}
          {isCredit && (
            <div className="mt-3.5 rounded-xl px-3.5 py-2.5 shadow-[inset_0_0_0_1px_var(--color-line)]">
              <div className="flex justify-between py-1 text-[13px] text-body">
                <span>Already paid</span>
                <span className="font-tight text-[13.5px] font-semibold tabular-nums text-good-text">{formatCurrency(alreadyPaid)}</span>
              </div>
              {covered > 0.005 && (
                <div className="flex justify-between py-1 text-[13px] text-body">
                  <span>Covered by a waiting payment</span>
                  <span className="font-tight text-[13.5px] font-semibold tabular-nums text-amber-text">{formatCurrency(covered)}</span>
                </div>
              )}
              <div className="flex justify-between py-1 text-[13px] text-body">
                <span>Still due</span>
                <span className={`font-tight text-[13.5px] font-semibold tabular-nums ${stillDue > 0.005 ? 'text-bad-text' : 'text-mute'}`}>{formatCurrency(stillDue)}</span>
              </div>
              <label className="mt-2 block">
                <span className={lbl}>Pay now, optional</span>
                <input type="number" step="0.01" min="0" value={paidNow}
                  onChange={e => { paidSeen.current = alreadyPaid; setPaidNow(e.target.value); }}
                  placeholder={stillDue > 0.005 ? `Up to ${formatCurrency(stillDue)}` : 'Nothing left to pay'}
                  disabled={stillDue <= 0.005 || !!refused}
                  className={`${field} text-right`} />
              </label>
              {refused && <p className="mt-1.5 text-[12px] font-semibold text-bad-text">{refused}</p>}
              {payTooMuch ? (
                <p className="mt-1.5 text-[12px] font-semibold text-bad-text">
                  That is more than the {formatCurrency(stillDue)} still owed. Anything beyond the
                  bill is an advance and belongs on the supplier, not here.
                </p>
              ) : payNum > 0 ? (
                <p className="mt-1.5 text-[12px] text-mute">
                  Recorded as a payment against this bill once it saves, leaving{' '}
                  <b className="text-ink">{formatCurrency(stillDue - payNum)}</b> owing.
                </p>
              ) : null}
            </div>
          )}

          <Button type="submit" disabled={invalid || saving} className="mt-4 h-11 w-full font-tight !font-semibold !text-[14px]">
            {saving ? 'Saving…' : 'Save changes'}
          </Button>
          <Button type="button" variant="secondary" className="mt-2 w-full" onClick={onCancel} disabled={saving}>Cancel</Button>
        </aside>

        {priceFlags && (
          <PriceCheckDialog flagged={priceFlags} saving={saving} onConfirm={save}
            onChange={() => { focusAmount(priceFlags[0]?.key); setPriceFlags(null); }} />
        )}
      </form>
    </>
  );
};

export default BillEditForm;
