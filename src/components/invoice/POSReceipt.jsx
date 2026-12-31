import { formatPrintQty } from '../../lib/units';
import React, { useEffect } from 'react';
import { useDialogClose } from '../../hooks/useDialogClose';
import { createPortal } from 'react-dom';
import { X, Printer } from 'lucide-react';
import { isCancelledInvoice } from '../../lib/invoiceList';
import { QRCodeSVG } from 'qrcode.react';
import { formatDate, formatTime } from '../../lib/utils';
import BillBarcode from './BillBarcode';
import ShadowProbe from '../../lib/rustcore/ShadowProbe';
import { receiptDiscountRows, chargeRows } from './receiptTotals';
import { invoiceBillDiscount } from '../../lib/invoiceBillDiscount';
import { roundPaisa } from '../../lib/orderDiscount';
import { splitGst } from '../../pages/sales/lib/posTotals';
import { noNegZero } from '../../lib/utils';
import { resolveBillSettings, billLabel } from '../../lib/billSettings';

const LINE  = '--------------------------------';
const DLINE = '================================';
// A word too long for 58 mm paper (a UPI ID, a name typed without spaces) goes
// on to the next line instead of off the paper. Any other text prints with the
// very markup it always had, and a figure never breaks.
const breakLong = (...texts) => (texts.some((t) => /\S{20,}/.test(String(t ?? ''))) ? { overflowWrap: 'anywhere' } : undefined);

/**
 * How a line sold by the packet prints: the packets and the packet price the
 * customer bought, not the base units it is stored in. Only when the packet
 * figures are whole and come to the same money as the line; else null.
 */
const packView = (i) => {
  const unit = String(i.sellUnitName || '').trim();
  const qty = Number(i.sellQty);
  const rate = Number(i.sellUnitPrice);
  if (!unit || !(qty > 0) || !(rate > 0)) return null;
  const line = parseFloat(i.qty || i.quantity || 1) * parseFloat(i.rate || i.price || 0);
  return Math.abs(qty * rate - line) < 0.05 ? { unit, qty, rate } : null;
};

// tendered: optional transient value (number) — when set + > grand total,
// receipt renders "Tendered / Change" rows. Lost after print since cash
// tendered isn't stored on the sale row.
// shadowSale: the saved sales row this receipt prints, from the callers that
// print a saved sale (SalePrintDispatcher, /embed/receipt). Only the Rust core
// shadow reads it (lib/rustcore, off unless the demo shop and the browser
// flag); nothing on the receipt comes from it.
// slip: set only by the slip printed right after a sale (CashBillPrint), built
// by slipReceipt() from the bill as it was saved: { title, notice, pay, items,
// qty, named, charges }. That slip keeps its own title and its "Not a tax
// invoice" line, never prints the customer's account (their balance is not
// known at that moment), and leaves the shop's terms to the reprint: every shop
// row starts with a standard terms text, and this slip has never carried one. A reprint (no slip) prints as always.
const POSReceipt = ({ invoice, businessProfile, client, onClose, tendered = null, bare = false, shadowSale = null, slip = null, currencySymbol = '₹' }) => {
  useDialogClose(onClose, { enabled: !bare }); // bare renders inline, not as an overlay
  const biz = businessProfile || {};
  const cli = client || { name: invoice?.client_name || 'Walk-in' };
  const s   = resolveBillSettings(biz.bill_settings);
  const L   = (k, def) => billLabel(s.labels, k, def);
  // Thermal paper geometry — 58mm or 80mm, no distortion.
  const pwMM = s.paper_width === '58' ? 58 : 80;
  const pwPx = s.paper_width === '58' ? 219 : 302;

  // The receipt window's own print rules: they hide everything but that window, so a
  // receipt shown inline must not bring them.
  useEffect(() => {
    if (bare) return undefined;
    const style = document.createElement('style');
    style.id = 'pos-receipt-print-css';
    style.textContent = `
      @media print {
        @page { size: ${pwMM}mm auto; margin: 0; }
        html, body {
          background: white !important;
          margin: 0 !important; padding: 0 !important;
          -webkit-print-color-adjust: exact !important;
          print-color-adjust: exact !important;
        }
        body > *:not(#pos-receipt-portal) { display: none !important; }
        #pos-receipt-portal {
          position: static !important; background: white !important;
          overflow: visible !important; display: block !important;
          padding: 0 !important; margin: 0 !important; height: auto !important;
        }
        #pos-receipt-portal .print-hidden { display: none !important; }
        #pos-receipt-sheet {
          width: ${pwMM}mm !important; transform: none !important;
          box-shadow: none !important; margin: 0 auto !important;
          padding: ${pwMM === 58 ? '2mm' : '4mm'} !important;
        }
      }
    `;
    document.head.appendChild(style);
    return () => { const el = document.getElementById('pos-receipt-print-css'); if (el) el.remove(); };
  }, [pwMM, bare]);

  if (!invoice) return null;

  // Tax-mode aware line math. In INCLUSIVE mode the printed rate IS
  // gross (customer pays exactly rate * qty); taxable is backed out per
  // line so the subtotal + CGST + SGST add up to grand_total. In
  // EXCLUSIVE mode the rate is net and tax is added on top.
  const taxMode = (biz.tax_mode || 'EXCLUSIVE').toUpperCase();
  const inclusive = taxMode === 'INCLUSIVE';
  const noGst     = taxMode === 'NONE'; // not filing GST — no tax split

  const items = (invoice.items || []).map(i => ({
    name:    i.name || 'Item',
    qty:     parseFloat(i.qty || i.quantity || 1),
    rate:    parseFloat(i.rate || i.price || 0),
    taxRate: parseFloat(i.taxRate ?? 0),
    imeis:   Array.isArray(i.imeis) ? i.imeis.filter(Boolean) : [],
    pack:    packView(i),
  }));

  const taxable = items.reduce((s, i) => {
    const gross = i.qty * i.rate;
    return s + (inclusive ? gross / (1 + i.taxRate / 100) : gross);
  }, 0);
  const totalTax = noGst ? 0 : items.reduce((s, i) => {
    const gross = i.qty * i.rate;
    return s + (inclusive
      ? gross - gross / (1 + i.taxRate / 100)
      : gross * i.taxRate / 100);
  }, 0);
  const grandTotal = parseFloat(invoice.grand_total ?? ((inclusive || noGst)
    ? items.reduce((s, i) => s + i.qty * i.rate, 0)
    : taxable + totalTax));
  const paidAmount = parseFloat(invoice.paid_amount ?? 0);
  const balance    = grandTotal - paidAmount;
  // Actual amount the customer handed over. Prefer the stored value (works on
  // reprint); fall back to the transient `tendered` prop right after a sale.
  const receivedRaw = invoice.amount_received != null
    ? parseFloat(invoice.amount_received)
    : (tendered != null ? parseFloat(tendered) : null);
  const received = Number.isFinite(receivedRaw) && receivedRaw > 0 ? receivedRaw : null;
  // Client's balance after this sale (negative = advance). Drives both the
  // money summary and whether the "payment due" terms line is worth printing.
  const totalOutstanding = Number(cli?.outstanding_balance ?? cli?.outstanding ?? 0);
  // A voided / failed / cancelled sale owes nothing — its receipt must
  // not show "PAYMENT DUE", a balance, or a scan-to-pay QR.
  const status  = String(invoice.payment_status ?? '').toUpperCase();
  const isVoid  = status === 'VOIDED' || status === 'FAILED' || status === 'CANCELLED' || isCancelledInvoice(invoice);
  const owesNothing = isVoid || (balance <= 0.001 && totalOutstanding <= 0.001);
  const isPaid  = status === 'PAID';
  // Read discount straight off the sale/invoice row. Old code derived
  // it from a tax-vs-total delta which double-counted on inclusive
  // sales and showed a phantom "Discount -41.40" against an equal
  // CGST+SGST 41.40, producing a meaningless cancel-out on the slip.
  const discount = Math.max(0, parseFloat(
    invoice.discount_total ?? invoice.discountTotal ?? invoice.discount ?? 0
  ));
  // A saved sale with a bill discount: the rows between Subtotal and TOTAL
  // follow the rule the bill was saved under (sales.gst_after_discount) and
  // add up to the stored total (receiptTotals.js). An invoice raised from a
  // discounted bill prints the same way, from the bill's discount copied on
  // to it (lib/invoiceBillDiscount: the invoice row keeps none). Any other
  // receipt, and a bill with no discount, prints as before.
  const billDisc = invoice.from_sale === true
    ? { discount, gstAfterDiscount: invoice.gst_after_discount === true, delivery: invoice.is_delivery === true }
    : invoiceBillDiscount(invoice);
  const saleTotals = billDisc && billDisc.discount > 0
    ? receiptDiscountRows({
      items, taxMode, discount: billDisc.discount,
      gstAfterDiscount: billDisc.gstAfterDiscount,
      grandTotal,
      delivery: billDisc.delivery,
      charges: slip?.charges,
      showDiscount: s.show_discount,
      showTaxBreakdown: s.show_tax_breakdown,
    })
    : null;

  // No bill discount: the GST is rounded to the paisa once and split with the
  // odd paisa on CGST (posTotals splitGst), so CGST + SGST add up to the GST
  // the total holds. Halving the unrounded GST printed 41.52 + 41.52 under a
  // GST of 83.05. On an INCLUSIVE shop the taxable value printed is the
  // lines less that same rounded GST, so Subtotal + CGST + SGST = the lines.
  const gstPrinted = roundPaisa(totalTax);
  const { cgst: cgstPrinted, sgst: sgstPrinted } = splitGst(gstPrinted);
  const itemsTotal = items.reduce((acc, i) => acc + i.qty * i.rate, 0);
  const taxablePrinted = inclusive ? roundPaisa(roundPaisa(itemsTotal) - gstPrinted) : taxable;

  // No bill discount: what the stored total holds beyond the lines (delivery,
  // service charge) prints as its own row, so the slip adds up. On a reprint
  // only money on top is named; an old bill saved below its lines prints as
  // it always has. A saved bill does not keep the GST mode it was made in, so
  // on a shop that does not add GST today, a gap as big as the GST its lines
  // would add may BE that GST: it is left without a row, never misnamed.
  const showTaxRows = s.show_tax_breakdown && totalTax > 0;
  const subtotalPrinted = showTaxRows ? taxablePrinted : taxable + totalTax;
  const rest = grandTotal - roundPaisa(subtotalPrinted) - (showTaxRows ? cgstPrinted + sgstPrinted : 0);
  const gstOnTop = roundPaisa(items.reduce((acc, i) => acc + i.qty * i.rate * i.taxRate / 100, 0));
  const mayBeGst = (inclusive || noGst) && gstOnTop > 0 && rest > gstOnTop - 0.02;
  const extraRows = !saleTotals && (slip || (invoice.from_sale === true && rest > 0.004 && !mayBeGst))
    ? chargeRows(roundPaisa(rest), { delivery: invoice.is_delivery === true, charges: slip?.charges, deliveryLabel: 'Delivery / other charges' })
    : [];

  // Text only: a figure that rounds to 0.00 prints 0.00, never -0.00.
  const fmt  = (n) => noNegZero(n).toFixed(2);

  // The actual receipt body — same markup in both modes.
  const sheet = (
    <div
      id="pos-receipt-sheet"
      className={bare
        ? 'bg-white font-mono text-[11px] leading-tight px-3 py-4'
        : 'bg-white font-mono text-[11px] leading-tight px-3 py-4 shadow-2xl'}
      style={{ fontFamily: "'Courier New', Courier, monospace", width: `${pwPx}px` }}
    >
        {/* Rust core second opinion on this saved sale (renders nothing). */}
        {shadowSale && (
          <ShadowProbe where="receipt" tenantId={shadowSale.tenant_id || biz.tenant_id} billId={shadowSale.id}
            build={(ps) => ps.receiptShadow(shadowSale, { taxMode, items, taxable: taxablePrinted, totalTax, cgst: cgstPrinted, sgst: sgstPrinted, grandTotal, discount, rows: saleTotals?.rows })} />
        )}
        {/* ── Business Header ─────────────────────────────── */}
        <div className="text-center mb-1" style={breakLong(biz.name, biz.address, biz.phone, biz.gst_no)}>
          {s.show_business_name && <div className="text-[14px] font-black uppercase tracking-wide">{biz.name || 'BUSINESS NAME'}</div>}
          {s.show_address  && biz.address && <div className="text-[10px] mt-0.5 whitespace-pre-wrap">{biz.address}</div>}
          {s.show_phone    && biz.phone   && <div className="text-[10px]">{L('phone', 'Ph:')} {biz.phone}</div>}
          {s.show_gstin    && biz.gst_no  && <div className="text-[10px]">{L('gstin', 'GSTIN:')} {biz.gst_no}</div>}
        </div>

        <div className="text-center text-[10px] my-1">{DLINE}</div>
        <div className="text-center text-[11px] font-bold uppercase tracking-widest" style={breakLong(slip ? slip.title : s.bill_title)}>{slip ? slip.title : s.bill_title}</div>
        <div className="text-center text-[10px]">{LINE}</div>

        {/* ── Invoice Meta ─────────────────────────────────── */}
        {(s.show_bill_no || s.show_date) && (
          <div className="text-[10px] flex justify-between">
            <span>{s.show_bill_no ? `#${invoice.invoice_number || invoice.id?.split('-').pop()}` : ''}</span>
            {/* invoice_date is date-only; the time it was rung up is on
                created_at. Two bills to the same customer on one day are
                otherwise indistinguishable — which is when a customer asks. */}
            <span>{s.show_date ? [
              formatDate(invoice.invoice_date || invoice.date),
              formatTime(invoice.created_at),
            ].filter(Boolean).join(' · ') : ''}</span>
          </div>
        )}

        {/* ── Customer ─────────────────────────────────────── */}
        {s.show_customer_name && cli.name && cli.name !== 'Walk-in' && (
          <div className="text-[10px] mt-0.5" style={breakLong(cli.name)}>{L('billTo', 'Bill To:')} <span className="font-bold">{cli.name}</span></div>
        )}
        {s.show_customer_phone && cli.phone && <div className="text-[10px]">{L('phone', 'Ph:')} {cli.phone}</div>}
        {s.show_customer_gstin && (cli.gstin || cli.gst_no) && <div className="text-[10px]">{L('gstin', 'GSTIN:')} {cli.gstin || cli.gst_no}</div>}

        {slip?.pay && <div className="text-[10px]">Pay: {slip.pay}</div>}

        <div className="text-[10px] my-1">{LINE}</div>

        {/* ── Column Headers ───────────────────────────────── */}
        <div className="text-[10px] flex">
          <span className="flex-1 font-bold">ITEM</span>
          <span className="w-6 text-right font-bold">QT</span>
          <span className="w-14 text-right font-bold">RATE</span>
          <span className="w-14 text-right font-bold">AMT</span>
        </div>
        <div className="text-[10px] mb-1">{LINE}</div>

        {/* ── Items ────────────────────────────────────────── */}
        {items.map((item, idx) => {
          const amt = item.qty * item.rate;
          const rate = fmt(item.pack ? item.pack.rate : item.rate);
          // Rs 1 lakh and more fills its column: the columns grow, with a gap.
          const col = Math.max(rate.length, fmt(amt).length) > 8 ? 'min-w-14 shrink-0 pl-1' : 'w-14';
          return (
            <div key={idx} className="text-[10px]">
              <div className={breakLong(item.name) ? 'font-semibold' : 'font-semibold truncate'} style={breakLong(item.name)}>{item.name}{item.pack ? ` · ${formatPrintQty(item.pack.qty)} ${item.pack.unit}` : ''}</div>
              <div className="flex">
                {/* No per-line GST label when the business isn't charging or
                    filing GST (tax mode NONE) — the totals already show no
                    CGST/SGST, so printing "GST 18%" per item was misleading. */}
                <span className="flex-1 text-[9px] text-gray-500">
                  {!noGst && item.taxRate > 0 ? `GST ${item.taxRate}%` : ''}
                </span>
                <span className="w-8 text-right">{formatPrintQty(item.pack ? item.pack.qty : item.qty)}</span>
                <span className={`${col} text-right`}>{rate}</span>
                <span className={`${col} text-right font-semibold`}>{fmt(amt)}</span>
              </div>
              {item.imeis.length > 0 && (
                <div className="text-[8px] text-gray-500 leading-tight">
                  {item.imeis.map((sn, j) => <div key={j}>IMEI: {sn}</div>)}
                </div>
              )}
            </div>
          );
        })}

        <div className="text-[10px] mt-1">{LINE}</div>

        {slip && (
          <div className="text-[10px] flex justify-between"><span>Items / Qty</span><span>{slip.items} / {formatPrintQty(slip.qty)}</span></div>
        )}

        {/* ── Totals ───────────────────────────────────────── */}
        {/* Subtotal must tie with TOTAL on the slip. When the CGST/SGST
            breakdown is shown, subtotal is the taxable base (base + taxes
            = total). When the breakdown is HIDDEN, printing the base made
            the receipt look wrong (e.g. Subtotal 4894.07 → TOTAL 5775 with
            nothing in between) — show the gross sum instead. */}
        {saleTotals ? (
          <div className="text-[10px] space-y-0.5">
            {saleTotals.rows.map((r) => (
              <div key={r.key} className="flex justify-between">
                <span>{r.key === 'subtotal' ? L('subtotal', 'Subtotal') : r.label}</span>
                <span>{r.sign === '-' ? `- ${fmt(r.amount)}` : fmt(r.amount)}</span>
              </div>
            ))}
          </div>
        ) : (
        <div className="text-[10px] space-y-0.5">
          <div className="flex justify-between">
            <span>{L('subtotal', 'Subtotal')}</span>
            <span>{fmt(subtotalPrinted)}</span>
          </div>
          {s.show_discount && discount > 0 && (
            <div className="flex justify-between">
              <span>Discount</span>
              <span>- {fmt(discount)}</span>
            </div>
          )}
          {showTaxRows && (
            <>
              <div className="flex justify-between">
                <span>CGST</span>
                <span>{fmt(cgstPrinted)}</span>
              </div>
              <div className="flex justify-between">
                <span>SGST</span>
                <span>{fmt(sgstPrinted)}</span>
              </div>
            </>
          )}
          {extraRows.map((r) => (
            <div key={r.key} className="flex justify-between">
              <span>{r.label}</span>
              <span>{fmt(r.amount)}</span>
            </div>
          ))}
          {invoice.round_off !== 0 && invoice.round_off && (
            <div className="flex justify-between">
              <span>Round Off</span>
              <span>{fmt(parseFloat(invoice.round_off))}</span>
            </div>
          )}
        </div>
        )}

        <div className="text-[10px] my-1">{DLINE}</div>
        <div className="flex justify-between text-[13px] font-black">
          <span>{L('total', 'TOTAL')}</span>
          <span>{currencySymbol}{fmt(grandTotal)}</span>
        </div>

        {/* ── Money summary ────────────────────────────────────
            One plain-language block so the customer can read, in order:
            what this bill was, what they handed over, what's left on this
            bill, what older bills still owe, and the single bottom-line
            figure. Printed even when nothing was paid (credit sale) —
            that's exactly when they need to see what they owe. */}
        {!isVoid && (() => {
          const totalOut  = totalOutstanding;     // balance after this sale
          const olderDue  = totalOut - balance;   // unpaid from earlier bills
          const excess    = received != null ? received - grandTotal : 0;
          // Account lines apply to any registered client — including one who
          // just cleared everything, who should still see "YOU OWE NOW 0.00"
          // as proof. Keying this off a non-zero balance hid the summary at
          // exactly that moment and mislabelled the extra as change.
          const isRegistered = !!(cli?.id || invoice?.client_id);
          const showAccount  = !slip && s.show_party_balance && isRegistered;
          return (
            <>
              <div className="text-[10px] my-0.5">{LINE}</div>
              <div className="text-[10px] space-y-0.5">
                <div className="flex justify-between">
                  <span>Bill amount</span>
                  <span>{fmt(grandTotal)}</span>
                </div>
                <div className="flex justify-between">
                  <span>Paid on this bill</span>
                  <span>{fmt(paidAmount)}</span>
                </div>
                {balance > 0.001 && (
                  <div className="flex justify-between font-bold">
                    <span>Still due on this bill</span>
                    <span>{fmt(balance)}</span>
                  </div>
                )}

                {/* What the customer actually handed over, when it differs. */}
                {received != null && received > paidAmount + 0.01 && (
                  <>
                    <div className="flex justify-between border-t border-dashed border-black/30 mt-1 pt-1">
                      <span>Cash received</span>
                      <span>{fmt(received)}</span>
                    </div>
                    {excess > 0.01 && (
                      <div className="flex justify-between">
                        {/* For a registered client the surplus may have gone to
                            dues, been returned as change, or split between the
                            two — the receipt only sees the final balance, so
                            don't claim it all went "to account". The YOU OWE NOW
                            line below is the authoritative figure.

                            "Extra received" read as "we kept this", which put it
                            at odds with a YOU OWE NOW that had not moved: a
                            customer handed 1,515 on a 330 bill saw 1,185 extra
                            AND the full 2,785 still owed, and neither line
                            explained the other. State the fact and let the
                            balance speak — same wording as the invoice screen
                            (surplusLabel in checkoutMoney.js). A walk-in has no
                            account, so for them the surplus IS change. */}
                        <span>{showAccount || slip?.named ? 'Paid over this bill' : 'Change returned'}</span>
                        <span>{fmt(excess)}</span>
                      </div>
                    )}
                  </>
                )}

                {showAccount && (
                  <>
                    {olderDue > 0.001 && (
                      <div className="flex justify-between border-t border-dashed border-black/30 mt-1 pt-1">
                        <span>Older bills still due</span>
                        <span>{fmt(olderDue)}</span>
                      </div>
                    )}
                    <div className="flex justify-between font-black text-[11px] border-t border-black/40 mt-1 pt-1">
                      <span>{totalOut < -0.001 ? 'ADVANCE WITH US' : 'YOU OWE NOW'}</span>
                      <span>{fmt(Math.abs(totalOut))}</span>
                    </div>
                    {totalOut < -0.001 && (
                      <div className="text-[9px] text-center">(we will use it on your next bill)</div>
                    )}
                  </>
                )}
              </div>
            </>
          );
        })()}

        <div className="text-[10px] my-1">{DLINE}</div>

        {/* ── Payment status ───────────────────────────────── */}
        {s.show_payment_status && (
          <div className="text-center text-[10px] font-bold uppercase tracking-widest">
            {isVoid ? '*** VOIDED ***' : isPaid ? '*** PAID ***' : '*** PAYMENT DUE ***'}
          </div>
        )}

        {/* ── The bill's number, scannable ─────────────────── */}
        {s.show_barcode && (invoice?.invoice_number || invoice?.id) && (
          <div className="mt-2">
            <BillBarcode
              value={invoice.invoice_number || invoice.id}
              /* 58mm paper is 219px wide; a 1.6px bar overflows it. */
              width={s.paper_width === '58' ? 1.1 : 1.6}
              height={34}
              fontSize={9}
            />
          </div>
        )}

        {/* ── Footer ───────────────────────────────────────── */}
        <div className="text-[10px] my-1">{LINE}</div>
        <div className="text-center text-[10px] space-y-0.5" style={breakLong(s.footer_message, biz.upi_id, biz.invoice_terms)}>
          {s.show_footer && s.footer_message && <div className="font-bold">{s.footer_message}</div>}
          {slip?.notice && <div>{slip.notice}</div>}
          {s.show_upi && biz.upi_id && (() => {
            // Only render a "Scan to pay" QR when something is actually
            // owed — paid sales hide the QR entirely (avoids confused
            // re-payments) and the QR amount is the outstanding balance,
            // not the gross bill, so partial-paid sales don't trigger
            // an overpayment.
            const total = Number(invoice?.grand_total || invoice?.totalAmount || 0);
            const paid  = Number(invoice?.paid_amount  || invoice?.paidAmount   || 0);
            const due   = Math.max(0, +(total - paid).toFixed(2));
            if (isVoid || isPaid || due <= 0) {
              // Voided or settled → show UPI ID footer only, never a QR.
              return <div className="mt-0.5">{L('upi', 'UPI:')} {biz.upi_id}</div>;
            }
            const note = `Sale ${invoice?.invoice_number || invoice?.id || ''} (Bal Due)`;
            const upiUri =
              `upi://pay?pa=${biz.upi_id}` +
              `&pn=${encodeURIComponent(biz.businessName || biz.name || 'Merchant')}` +
              `&am=${due.toFixed(2)}&cu=INR&tn=${encodeURIComponent(note)}`;
            return (
              <>
                <div className="mt-0.5">UPI: {biz.upi_id}</div>
                <div className="text-[10px] mt-0.5">
                  Balance Due: <b>₹{due.toFixed(2)}</b>
                </div>
                <div className="flex justify-center my-2">
                  <QRCodeSVG value={upiUri} size={96} level="M" includeMargin={false} />
                </div>
                <div className="text-center text-[10px] opacity-80">
                  Scan to pay ₹{due.toFixed(2)}
                </div>
              </>
            );
          })()}
          {!slip && s.show_terms && biz.invoice_terms && (() => {
            // Drop the "payment due within N days" sentence when there is
            // nothing left to pay — it read oddly under *** PAID ***. The
            // rest of the terms (return policy, jurisdiction) still print.
            const raw = biz.invoice_terms.split('\n').slice(0, 2).join('\n');
            if (!owesNothing) {
              return (
                <div className="text-[9px] text-gray-500 mt-1 whitespace-pre-wrap">{raw}</div>
              );
            }
            const kept = raw.split('.').map(x => x.trim()).filter(Boolean)
              .filter(sn => !/payment\s+due/i.test(sn));
            if (!kept.length) return null;
            return (
              <div className="text-[9px] text-gray-500 mt-1 whitespace-pre-wrap">
                {kept.join('. ') + '.'}
              </div>
            );
          })()}
        </div>
        <div className="text-[10px] mt-1">{DLINE}</div>
      </div>
  );

  // Bare mode (mobile WebPrint embed): render inline on a white page,
  // no portal, no toolbar, no backdrop. html2canvas would otherwise
  // capture the dark backdrop + "PRINT RECEIPT" button into the PDF.
  if (bare) {
    return sheet;
  }

  return createPortal(
    <div
      id="pos-receipt-portal"
      className="fixed inset-0 z-[70] flex flex-col items-center bg-[#E6E5E2] overflow-y-auto pb-8"
    >
      {/* Toolbar (web redesign, approved invoices-07). Sticky so Print and
          Close stay reachable on long receipts. */}
      <div className="print-hidden sticky top-0 z-10 w-full flex items-center gap-2.5 px-[18px] py-3 mb-[26px] bg-surface border-b border-sep text-ink">
        <button type="button" onClick={onClose} aria-label="Close" title="Close"
          className="m-press grid h-8 w-8 shrink-0 place-items-center rounded-xl bg-well text-ink-2 hover:bg-[#E8E8E7]">
          <X size={14} />
        </button>
        <div className="min-w-0">
          <h2 className="font-tight text-[16px] font-semibold tracking-[-0.01em]">POS Receipt</h2>
          <p className="truncate text-[12px] text-mute">
            {[invoice?.invoice_number || invoice?.id?.split('-').pop(), cli?.name].filter(Boolean).join(' · ')}
          </p>
        </div>
        <span className="flex-1" />
        <button type="button" onClick={() => window.print()}
          className="m-press inline-flex h-9 items-center gap-[7px] whitespace-nowrap rounded-pill bg-ink px-4 font-tight text-[13px] font-semibold text-white hover:bg-[#2A2F35]">
          <Printer size={15} /> Print receipt
        </button>
      </div>
      {sheet}
    </div>,
    document.body
  );
};

export default POSReceipt;
