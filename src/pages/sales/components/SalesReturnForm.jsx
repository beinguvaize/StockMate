import React, { useState, useMemo, useEffect, useRef, useCallback } from 'react';
import { Minus, Plus } from 'lucide-react';
import { Button } from '../../../components/ui/button';
import WriteFailure from '../../../components/invoices/WriteFailure';
import { formatCurrency, todayISOInAppTZ } from '../../../lib/utils';
import { dateBounds, dateProblem } from '../../../lib/billDate';
import { returnClientOf } from '../../../lib/returnClient';
import { returnRefund, returnableLines } from '../../../lib/returnRefund';
import {
  settleState, startingMethod, refundAmountProblem, refundFinePrint, returnButtonLabel, amountOf, refundFailure,
} from '../../../lib/clientRefund';
import ReturnSettle from './ReturnSettle';

/**
 * SalesReturnForm — accepts a sale record and lets user pick
 * which items to return + how many.
 *
 * Cash return and refund (mockup Web 1, Web 6): "How do you settle this?"
 * under Date and Reason. A named client keeps the return as credit (as
 * before) or takes money back now, up to client_refund_limit (read from the
 * server for this return's value; `readLimit`). A walk-in gets the full value
 * back. Needs a connection: offline, or when the limit cannot be read, only
 * Keep as credit is offered, with the reason.
 *
 *   readLimit(value) -> Promise<{ limit } | { error }>
 *   canRefund        can_refund(): true / false / null (still asking)
 *   online           navigator.onLine
 *   owingOn          names of the client's bills still owing (display)
 *   clientBalance    the client's stored balance (display)
 *   failure          the last failed save (the page keeps the form open)
 *   onReread         re-read after an unconfirmed save
 *   known            what the server knows of the bill (readReturnBill), or null; with
 *                    `unsure` ('asking' | 'failed') the figure can still change: said
 *                    beside it, and the button names no amount
 */
const SalesReturnForm = ({
  sale, clients, products = [], onSave, loading, onCancel = null, taxMode = 'EXCLUSIVE',
  readLimit = null, canRefund = null, online = true, owingOn = [], clientBalance = null,
  failure = null, onReread = null, cur = '₹', known = null,
}) => {
  const items = useMemo(() => returnableLines(sale), [sale]);

  const [returnItems, setReturnItems] = useState(
    () => items.map(it => ({ ...it, returnQty: '' }))
  );
  const [reason, setReason] = useState('');
  const [date, setDate] = useState(todayISOInAppTZ());

  // The bill's client, from where sales actually file it (shopId).
  const client = returnClientOf(sale, clients);

  const setQty = (idx, val) => {
    setReturnItems(prev => prev.map((it, i) => i === idx ? { ...it, returnQty: val } : it));
  };

  // The refund as the server records it (sales_return_refund_total): on a
  // bill made by the GST-after-discount rule, the units' value less their
  // share of the bill's discount, plus GST when prices were before GST.
  // In a shop without GST: their value less their part of the discount.
  // Any other bill: units x rate, as before.
  const refund = useMemo(() => returnRefund(
    sale,
    returnItems
      .map(it => ({ id: it.id, quantity: parseFloat(it.returnQty), rate: it.rate, taxRate: it.taxRate }))
      .filter(l => !isNaN(l.quantity) && l.quantity > 0),
    taxMode,
    known,
  ), [sale, returnItems, taxMode, known]);
  const returnTotal = refund.total;
  const unsure = known?.unsure || null;
  const picked = refund.lines.length > 0;
  const walkIn = !client.id;
  const value = Math.round(returnTotal * 100) / 100;

  // ── Settle: credit or money back ──
  const [choice, setChoice] = useState('credit');
  const [method, setMethod] = useState(() => startingMethod(sale));
  const [amount, setAmount] = useState('');
  const amountTouched = useRef(false);
  const [lim, setLim] = useState({ value: null, limit: null, error: null, loading: false });
  const asked = useRef(0);

  const fetchLimit = useCallback(async (v) => {
    if (!readLimit || walkIn || !(v > 0) || !online || canRefund === false) return;
    const n = ++asked.current;
    setLim((p) => ({ ...p, value: v, loading: true, error: null }));
    const res = await readLimit(v);
    if (n !== asked.current) return; // a newer value was asked for
    if (res?.error) {
      console.error('[returns] client_refund_limit failed:', res.error);
      setLim({ value: v, limit: null, error: String(res.error?.message || res.error), loading: false });
    } else {
      setLim({ value: v, limit: res.limit, error: null, loading: false });
    }
  }, [readLimit, walkIn, online, canRefund]);

  // The most depends on the return's value: ask again when it settles.
  useEffect(() => {
    if (walkIn || !(value > 0)) return undefined;
    const t = setTimeout(() => fetchLimit(value), 300);
    return () => clearTimeout(t);
  }, [value, walkIn, fetchLimit]);

  const limitNow = lim.value === value ? lim.limit : null;
  const state = walkIn ? null : settleState({
    online, canRefund, limit: limitNow, limitError: lim.value === value ? lim.error : null,
    loading: lim.loading || lim.value !== value, value,
    salePaid: Number(sale?.paidAmount ?? sale?.paid_amount ?? (String(sale?.paymentMethod || '').toUpperCase() === 'CREDIT' ? 0 : sale?.totalAmount)) || 0,
  });
  // Money back is only possible with both cards on screen.
  const giveBack = (walkIn && value > 0) || (choice === 'back' && value > 0 && state?.mode === 'choice');
  // The amount starts at the most (Phone 1), until the person types.
  useEffect(() => {
    if (!amountTouched.current && limitNow != null) setAmount(limitNow > 0 ? String(limitNow) : '');
  }, [limitNow]);
  const setAmountTyped = (v) => { amountTouched.current = true; setAmount(v); };

  const sorted = failure ? refundFailure(failure) : null;
  const unconfirmed = sorted?.kind === 'unconfirmed';
  const serverLine = sorted?.kind === 'overLimit' ? sorted.message : '';
  const amountProblem = giveBack && !walkIn ? refundAmountProblem(amount, limitNow, cur) : '';
  const fine = giveBack && !walkIn ? refundFinePrint({ limit: limitNow, amount }) : '';

  const handleSubmit = (e) => {
    e.preventDefault();
    const badDate = dateProblem(date, { what: 'return' });
    if (badDate) { alert(badDate); return; }
    const selected = returnItems.filter(it => {
      const q = parseFloat(it.returnQty);
      return !isNaN(q) && q > 0;
    });
    if (selected.length === 0) {
      alert('Enter return quantity for at least one item.');
      return;
    }
    for (const it of selected) {
      const q = parseFloat(it.returnQty);
      if (q > it.maxQty) {
        alert(`${it.name}: return qty (${q}) exceeds sold qty (${it.maxQty})`);
        return;
      }
    }

    const payload = {
      sale_id:      sale.id,
      invoice_id:   sale.invoiceId || sale.invoice_id || null,
      client_id:    client.id,
      client_name:  client.name,
      items:        selected.map(it => ({
        id:       it.id,
        name:     it.name,
        quantity: parseFloat(it.returnQty),
        rate:     it.rate,
        taxRate:  it.taxRate,
      })),
      total_amount: Math.round(returnTotal * 100) / 100,
      reason,
      date,
      // Money back: a walk-in sends the method only (the server pays the
      // full value back); a named client sends the amount and method.
      ...(walkIn ? { refund_method: method } : {}),
      ...(!walkIn && giveBack ? { refund_amount: amountOf(amount), refund_method: method } : {}),
    };
    if (!walkIn && giveBack && amountProblem) return;
    onSave(payload);
  };

  // The stepper's − and + move a line by one, between nothing and what was
  // sold; the box between them still takes any figure (a part kilo).
  const stepQty = (idx, delta) => {
    setReturnItems(prev => prev.map((it, i) => {
      if (i !== idx) return it;
      const cur = parseFloat(it.returnQty) || 0;
      const next = Math.min(it.maxQty, Math.max(0, cur + delta));
      return { ...it, returnQty: next === 0 ? '' : String(next) };
    }));
  };

  if (!sale || items.length === 0) {
    return (
      <div className="text-center py-8 text-[13px] text-body">
        No line items found on this sale.
        {onCancel && (
          <div className="mt-4"><Button variant="secondary" onClick={onCancel}>Close</Button></div>
        )}
      </div>
    );
  }

  const label = 'block mb-1.5 font-tight text-[12.5px] font-semibold text-ink-2';
  const fieldCls = 'w-full h-9 rounded-[10px] bg-surface px-3 text-[13.5px] text-ink shadow-[inset_0_0_0_1px_var(--color-line)] outline-none transition-shadow duration-(--dur-press) placeholder:text-mute focus:shadow-[inset_0_0_0_2px_var(--color-ink)]';

  return (
    <form onSubmit={handleSubmit}>
      {/* Sale context */}
      <div className="flex items-center gap-3 rounded-xl bg-tile px-3 py-2.5 mb-3">
        <div className="min-w-0">
          <span className="font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">Original sale</span>
          <b className="block font-tight text-[13.5px] font-semibold text-ink truncate">
            #{sale.id?.split('-').pop()}{client.name ? ` · ${client.name}` : ''}
          </b>
        </div>
        <span className="ml-auto font-tight font-semibold tabular-nums">{formatCurrency(sale.totalAmount ?? sale.total_amount)}</span>
      </div>

      {/* Items */}
      <span className={label}>Choose what comes back</span>
      <div>
        {returnItems.map((it, idx) => {
          const q = parseFloat(it.returnQty);
          const lineVal = q > 0 ? q * it.rate : 0;
          return (
            <div key={it.id || idx} className="grid grid-cols-[minmax(0,1fr)_auto_auto] items-center gap-3 py-2.5 border-t border-sep first:border-t-0">
              <div className="min-w-0">
                <b className="block font-tight text-[13.5px] font-semibold text-ink truncate">{it.name}</b>
                <small className="text-[12px] text-mute tabular-nums">Sold {it.maxQty} at {formatCurrency(it.rate)}</small>
              </div>
              <div className="flex items-center rounded-pill bg-well h-7 focus-within:shadow-[inset_0_0_0_2px_var(--color-ink)]">
                <button type="button" onClick={() => stepQty(idx, -1)} aria-label={`One less ${it.name}`}
                  className="m-press grid place-items-center w-7 h-7 rounded-xl text-ink-2 hover:bg-[#E8E8E7]"><Minus size={13} /></button>
                <input
                  type="number"
                  min="0"
                  max={it.maxQty}
                  step="any"
                  placeholder="0"
                  aria-label={`Quantity of ${it.name} to return`}
                  className="w-11 h-7 bg-transparent text-center font-tight text-[13px] font-semibold tabular-nums outline-none [appearance:textfield] [&::-webkit-inner-spin-button]:appearance-none [&::-webkit-outer-spin-button]:appearance-none"
                  value={it.returnQty}
                  onChange={e => setQty(idx, e.target.value)}
                />
                <button type="button" onClick={() => stepQty(idx, 1)} aria-label={`One more ${it.name}`}
                  className="m-press grid place-items-center w-7 h-7 rounded-xl text-ink-2 hover:bg-[#E8E8E7]"><Plus size={13} /></button>
              </div>
              <span className={`min-w-[64px] text-right font-tight font-semibold tabular-nums ${lineVal > 0 ? 'text-ink' : 'text-faint'}`}>
                {formatCurrency(lineVal)}
              </span>
            </div>
          );
        })}
      </div>

      <div className="flex justify-between mt-1.5 pt-3 border-t border-line font-tight text-[14px] font-semibold">
        <span>Total return value</span>
        <span className="tabular-nums">{formatCurrency(returnTotal)}</span>
      </div>
      {refund.lines.length > 0 && (refund.gst > 0 || refund.less > 0) && (
        <small className="block mt-1 text-[12px] text-mute tabular-nums">
          {refund.less > 0 ? `Less ${formatCurrency(refund.less)} of the bill's discount. ` : ''}
          {refund.gst > 0 ? `${refund.mode === 'INCLUSIVE' ? 'Includes' : 'Plus'} ${formatCurrency(refund.gst)} GST.` : ''}
        </small>
      )}

      {unsure && picked && (
        <p role="status" data-testid="figure-unsure" className="mt-2 rounded-[10px] bg-amber-soft px-3 py-2 text-[12.5px] text-amber-text">
          {unsure === 'asking' ? 'Checking how this bill was made. The amount may still change.'
            : 'This bill could not be checked, so the amount may change. The server works it out when you save.'}
        </p>
      )}

      <div className="grid grid-cols-2 gap-3 mt-3.5">
        <div>
          <label htmlFor="ret-date" className={label}>Date</label>
          <input
            id="ret-date"
            required
            type="date"
            className={fieldCls}
            value={date}
            {...dateBounds()}
            onChange={e => setDate(e.target.value)}
          />
        </div>
        <div>
          <label htmlFor="ret-reason" className={label}>Reason</label>
          <input
            id="ret-reason"
            type="text"
            className={fieldCls}
            placeholder="Damaged, wrong item"
            value={reason}
            onChange={e => setReason(e.target.value)}
          />
        </div>
      </div>

      {picked && value === 0 && (
        <p className="mt-3 text-[12.5px] text-body" data-testid="nothing-back">Nothing was paid for these, so nothing goes back. They return to stock.</p>
      )}
      {!(picked && value === 0) && <ReturnSettle walkIn={walkIn} value={value} unsure={!!unsure} cur={cur} state={state} choice={choice}
        onChoice={(c) => setChoice(c)} method={method} onMethod={setMethod}
        amount={amount} onAmount={setAmountTyped} limit={limitNow} owingOn={owingOn}
        clientName={client.name || ''} balance={clientBalance} serverLine={serverLine}
        onRetryLimit={() => fetchLimit(value)} disabled={loading || unconfirmed} />}
      {giveBack && !walkIn && amountProblem && !amountProblem.startsWith('Only') && (
        <p className="mt-2 text-[12.5px] text-body" data-testid="amount-hint">{amountProblem}</p>
      )}

      {failure && sorted?.kind === 'billWaiting' && (
        <p role="alert" data-testid="bill-waiting" className="mt-3 rounded-[10px] bg-amber-soft px-3 py-2.5 text-[12.5px] text-amber-text">
          {sorted.message}
        </p>
      )}
      {failure && (sorted?.kind === 'unconfirmed' || sorted?.kind === 'refused' || sorted?.kind === 'hasRefund') && (
        <WriteFailure error={failure} noun="return" className="mt-3" onReread={onReread || undefined} />
      )}

      <div className="mt-5 flex flex-wrap items-center gap-2">
        {fine && <p className="mr-auto basis-full text-[12px] text-mute sm:basis-auto sm:max-w-[280px]">{fine}</p>}
        <div className="flex flex-1 gap-2 [&>*]:flex-1">
          {onCancel && <Button variant="secondary" onClick={onCancel} disabled={loading}>Cancel</Button>}
          <Button
            type="submit"
            disabled={loading || !picked || unconfirmed || (giveBack && !walkIn && !!amountProblem)}
          >
            {returnButtonLabel({ busy: loading, value: unsure ? 0 : value, giveBack, amount: unsure ? '' : walkIn ? value : amount, cur })}
          </Button>
        </div>
      </div>
    </form>
  );
};

export default SalesReturnForm;
