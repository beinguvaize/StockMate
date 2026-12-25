/**
 * ⚠️ STRICT VISUAL LOCK: PREMIUM GST INVOICE v2.0
 * -----------------------------------------------
 * This component replicates the exact professional GST layout.
 * Optimized for A4 precision and high-fidelity business branding.
 */

import { formatDay } from '../../lib/formatDay';
import React, { useState, useEffect } from 'react';
import { resolveColumns, spanOf, columnCount, GST_INVOICE_COLUMNS } from '../../lib/invoiceColumns';
import { useDialogClose } from '../../hooks/useDialogClose';
import { createPortal } from 'react-dom';
import {
  Printer, Share2, ZoomIn, ZoomOut, Maximize2, X,
  Phone, Globe, Mail, MapPin, Landmark, QrCode
} from 'lucide-react';
import { formatINR, amountToWords } from '../../lib/gstEngine';
import { INVOICE_LAYOUTS, DEFAULT_DOC_TEXTS, DEFAULT_INV_OPTS, Editable, CustomFields } from './invoiceLayouts';
import { formatDate, formatTime } from '../../lib/utils';
import { QRCodeSVG } from 'qrcode.react';
import BillBarcode from './BillBarcode';
import InvoiceModel from './invoiceModels';
import { resolveInvoiceTemplate, isInvoiceModel } from '../../lib/printSettings';
import { lineName, buildInvoicePrintData } from '../../lib/invoicePrintData';
import { clientPhone } from '../../lib/clientPhone';
import ShadowProbe from '../../lib/rustcore/ShadowProbe';
import { invoiceDiscountTotals } from '../../lib/invoiceBillDiscount';
import { splitGst } from '../../pages/sales/lib/posTotals';
import { noNegZero } from '../../lib/utils';

const Totals = ({ k, v, bold }) => (
  <div className={`flex justify-between items-center py-0.5 ${bold ? 'font-bold' : ''}`}>
    <span className="text-slate-500">{k}</span>
    <span className="font-semibold tabular-nums">{v}</span>
  </div>
);

const InvoiceTemplate = ({ invoice, businessProfile, client, onPrint, onShare, onClose, onToggleMode, previewMode = false, themeOverride = null, editable = false, onEditText = null, textsOverride = null, optsOverride = null, accentOverride = null, customFieldsOverride = null,
  // The action bar's words, for a caller that is not showing an invoice from
  // the list (the document builder's manual bill). Default: as before.
  title = null, subtitle = null, printLabel = 'Print invoice' }) => {
  useDialogClose(onClose, { enabled: !previewMode }); // previewMode renders inline
  const [zoom, setZoom] = useState(100);

  // Inject print isolation CSS into <head> so it's guaranteed to apply
  useEffect(() => {
    const style = document.createElement('style');
    style.id = 'gst-invoice-print-css';
    style.textContent = `
      @media print {
        @page { size: A4; margin: 12mm 10mm; }
        html, body { background: white !important; margin: 0 !important; padding: 0 !important;
          -webkit-print-color-adjust: exact !important; print-color-adjust: exact !important; }
        body > *:not(#invoice-template-portal) { display: none !important; }
        #invoice-template-portal { position: static !important; inset: auto !important;
          background: #fff !important; backdrop-filter: none !important;
          -webkit-backdrop-filter: none !important; overflow: visible !important;
          padding: 0 !important; margin: 0 !important; display: block !important; height: auto !important; }
        #invoice-template-portal .print-hidden,
        #invoice-template-portal [class*="print:hidden"] { display: none !important; }
        #invoice-template-portal, #invoice-template-portal > div, #invoice-template-portal > div > div {
          flex: initial !important; display: block !important; overflow: visible !important;
          padding: 0 !important; margin: 0 !important; width: 100% !important;
          height: auto !important; max-height: none !important; }
        #invoice-print-area { transform: none !important; box-shadow: none !important;
          margin: 0 !important; width: 100% !important; min-height: 0 !important;
          height: auto !important; padding: 0 !important; }
        #invoice-template-portal .print-empty-row { display: none !important; }
        #invoice-print-area table { page-break-inside: auto; }
        #invoice-print-area tr { page-break-inside: avoid; page-break-after: auto; }
        #invoice-print-area thead { display: table-header-group; }
      }
    `;
    document.head.appendChild(style);
    return () => { const el = document.getElementById('gst-invoice-print-css'); if (el) el.remove(); };
  }, []);

  // Relaxed validation: Handle cases where businessProfile or client might be missing (e.g. Walk-in)
  if (!invoice) return null;
  
  const safeBusiness = businessProfile || {};
  const safeClient = client || { 
    name: invoice.client_name || 'Walk-in Customer', 
    address: '---', 
    contact: '---', 
    state: '' 
  };

  const handleZoom = (type) => {
    if (type === 'in' && zoom < 150) setZoom(zoom + 25);
    if (type === 'out' && zoom > 50) setZoom(zoom - 25);
    if (type === 'reset') setZoom(100);
  };

  // Purple Brand Color (Vibrant Purple from sample)
  const BRAND_COLOR = '#7c3aed';

  // Print/design prefs: tenant-level (business_profile.print_settings) is the
  // source of truth so web + mobile (embed WebView) print identically;
  // localStorage is only a same-browser fallback for older saves.
  const printPrefs = (() => {
    if (safeBusiness.print_settings && typeof safeBusiness.print_settings === 'object') {
      return safeBusiness.print_settings;
    }
    try {
      const tid = safeBusiness.tenant_id || 'default';
      return JSON.parse(localStorage.getItem(`print_settings_${tid}`))
        || JSON.parse(localStorage.getItem('print_settings_default')) || {};
    } catch { return {}; }
  })();
  // The saved design (per document type, then the old flat key); a shop that
  // never saved one gets DEFAULT_INVOICE_TEMPLATE (lib/printSettings).
  const invTheme = themeOverride || resolveInvoiceTemplate(printPrefs, safeBusiness);
  const isModel = isInvoiceModel(invTheme);

  // Customizable document texts (Settings -> Printing designer).
  const docTexts = textsOverride
    ? { ...DEFAULT_DOC_TEXTS, ...textsOverride }
    : { ...DEFAULT_DOC_TEXTS, ...(printPrefs.docTexts || {}) };

  const invOpts = { ...DEFAULT_INV_OPTS, ...(printPrefs.invOpts || {}), ...(optsOverride || {}) };

  // What the column registry needs to decide which columns exist: the bill
  // (interstate or not) and the print options (HSN on or off).
  const colCtx = { invoice, opts: invOpts };
  const invAccent = accentOverride || printPrefs.invAccent || '#0f172a';
  const customFields = customFieldsOverride || printPrefs.customFields || [];

  // Calculate row counts for filling up to 8 rows
  const minRows = 10;
  
  // Tax mode from business profile. INCLUSIVE = rate already includes GST.
  // EXCLUSIVE = GST added on top of rate. Default EXCLUSIVE for legacy.
  const taxMode = String(safeBusiness.tax_mode || invoice.tax_mode || 'EXCLUSIVE').toUpperCase();
  const isInclusive = taxMode === 'INCLUSIVE';
  const noGst       = taxMode === 'NONE'; // not filing GST — no tax split

  // Map items to a consistent structure first (needed for fallback tax calc).
  // For INCLUSIVE mode the rate already contains tax; back it out.
  const listItems = (invoice.items || []).map(item => {
    const qty  = parseFloat(item.qty || item.quantity || 0);
    const rate = parseFloat(item.rate || item.price || item.sellingPrice || 0);
    const taxRate = parseFloat(item.taxRate ?? 0);
    const lineTotal = qty * rate;
    const taxAmount = noGst ? 0 : (isInclusive
      ? lineTotal - (lineTotal / (1 + taxRate / 100))
      : lineTotal * taxRate / 100);
    const taxable   = (isInclusive && !noGst)
      ? lineTotal - taxAmount
      : lineTotal;
    return {
      name: lineName(item),
      sku: item.sku || item.hsn || '',
      hsn_code: item.hsn_code || item.hsn || '---',
      qty, unit: item.unit || 'PCS', rate, taxRate,
      taxAmount, taxable,
      total: (isInclusive || noGst) ? lineTotal : lineTotal + taxAmount,
    };
  });

  // An invoice raised from a bill with a bill discount (the invoice row keeps
  // none; lib/invoiceBillDiscount copies it from the bill): the totals print
  // Subtotal, Discount and the GST by the bill's own rule, adding up to the
  // stored total, as the bill's receipt does. Otherwise null: as before.
  const billTotals = invoiceDiscountTotals(invoice, {
    items: listItems, taxMode, interstate: !!(invoice.is_interstate || invoice.isInterstate),
  });
  // GST after the discount: each line prints its taxable value, GST and
  // amount after its share of the bill discount, so the line columns and the
  // HSN summary add up to the totals to the paisa. The rate stays the list
  // price. The old rule (GST before the discount): the lines as before.
  const billLines = billTotals?.lines || null;
  const items = billLines
    ? listItems.map((it, i) => ({
      ...it,
      taxable: billLines[i].taxable, taxAmount: billLines[i].gst, total: billLines[i].amount,
      cgst: billLines[i].cgst, sgst: billLines[i].sgst, igst: billLines[i].igst,
    }))
    : listItems;

  // Robust data mapping — fall back to recalculating from items when
  // stored tax fields are 0 (e.g. auto-created invoices from POS credit sales)
  const grandTotal    = parseFloat(invoice.grand_total ?? invoice.grandTotal ?? 0);
  const roundOff      = parseFloat(invoice.round_off ?? invoice.roundOff ?? 0);
  const paidAmount    = parseFloat(invoice.paid_amount ?? 0);
  const outstandingBalance = parseFloat(safeClient.outstanding_balance ?? safeClient.outstanding ?? 0);

  const derivedTaxable = items.reduce((s, i) => s + i.taxable,   0);
  const derivedTax     = items.reduce((s, i) => s + i.taxAmount, 0);
  const isInterstate   = invoice.is_interstate || invoice.isInterstate || false;

  const storedTaxable  = parseFloat(invoice.taxable_amount ?? invoice.taxable ?? 0);
  const storedTax      = parseFloat(invoice.tax_total ?? invoice.totalTax ?? 0);
  const storedCgst     = parseFloat(invoice.cgst_amount ?? invoice.cgst ?? 0);
  const storedSgst     = parseFloat(invoice.sgst_amount ?? invoice.sgst ?? 0);
  const storedIgst     = parseFloat(invoice.igst_amount ?? invoice.igst ?? 0);

  // Use stored values when non-zero; else derive from items. A derived GST
  // is rounded to the paisa once and split with the odd paisa on CGST
  // (posTotals splitGst), so CGST + SGST add up to the GST printed; halving
  // the unrounded figure could print 1 paisa short.
  const taxableAmount  = storedTaxable > 0 ? storedTaxable : derivedTaxable;
  const totalTax       = storedTax     > 0 ? storedTax     : derivedTax;
  const derivedHalves  = splitGst(totalTax);
  const cgstAmount     = storedCgst    > 0 ? storedCgst    : (isInterstate ? 0 : derivedHalves.cgst);
  const sgstAmount     = storedSgst    > 0 ? storedSgst    : (isInterstate ? 0 : derivedHalves.sgst);
  const igstAmount     = storedIgst    > 0 ? storedIgst    : (isInterstate ? derivedTax : 0);


  // The classic totals' GST label: the rate when every line has the same one;
  // with mixed rates a plain "CGST" (as the other layouts print), since the
  // first line's rate is not the bill's.
  const taxRates = [...new Set(items.map((i) => Number(i.taxRate) || 0))];
  const oneRate = taxRates.length === 1 ? taxRates[0] : null;
  const gstLabel = (name, divisor) => (oneRate != null ? `${name} @${oneRate / divisor}%` : name);
  // Text only: a figure that rounds to 0.00 prints 0.00, never -0.00.
  const f2 = (n) => noNegZero(parseFloat(n) || 0).toFixed(2);

  const emptyRowsNeeded = Math.max(0, minRows - items.length);

  // Data pack for alternative layouts (Modern / Compact / Letterhead).
  const layoutD = {
    business: safeBusiness,
    client: safeClient,
    invoice: {
      invoice_no: invoice.invoice_no || invoice.invoiceNo || invoice.id || '—',
      // The bill's own date; `date` is when the row was made.
      dateStr: formatDay(invoice.invoice_date || invoice.date || new Date(), 'en-IN', {}),
      due_date: invoice.due_date ? formatDay(invoice.due_date, 'en-IN', {}) : null,
      vehicle_no: invoice.vehicle_no || null,
      eway_no: invoice.eway_no || invoice.eway_bill_no || null,
    },
    partyBalance: outstandingBalance,
    customFields,
    items,
    totals: { taxable: taxableAmount, cgst: cgstAmount, sgst: sgstAmount, igst: igstAmount,
              totalTax, grand: grandTotal > 0 ? grandTotal : taxableAmount + totalTax,
              roundOff, paid: paidAmount,
              // A discounted bill: the rows the totals print instead (see billTotals).
              rows: billTotals ? billTotals.rows : null },
    isInterstate,
    amountWords: amountToWords(grandTotal > 0 ? grandTotal : taxableAmount + totalTax),
  };
  const AltLayout = INVOICE_LAYOUTS[invTheme] || null;

  const tree = (
    <div id={previewMode ? undefined : 'invoice-template-portal'}
      className={previewMode
        ? 'relative w-full flex flex-col items-center bg-transparent overflow-hidden'
        : 'fixed inset-0 z-[60] flex flex-col items-center bg-[#E6E5E2] overflow-hidden animate-fade-in print:bg-white print:p-0'}>
      {/* Rust core second opinion on a saved invoice (renders nothing). The
          figures handed over are the ones this page prints: the models'
          (buildInvoicePrintData, with the GST per rate) or the classic ones above. */}
      {!editable && invoice.id && (
        <ShadowProbe where="invoice" tenantId={invoice.tenant_id || safeBusiness.tenant_id} billId={invoice.id}
          build={(ps) => {
            if (isModel) {
              const d = buildInvoicePrintData({ invoice, business: safeBusiness, client: client || null });
              return ps.invoiceShadow(invoice, {
                taxMode, items: d.lines, taxable: d.totals.taxable, totalTax: d.totals.totalTax,
                cgst: d.totals.cgst, sgst: d.totals.sgst, igst: d.totals.igst, grand: d.totals.payable,
                interstate: d.meta.isInterstate, rateSummary: d.rateSummary, rows: d.discountRows,
              });
            }
            return ps.invoiceShadow(invoice, {
              taxMode, items, taxable: taxableAmount, totalTax, cgst: cgstAmount, sgst: sgstAmount, igst: igstAmount,
              grand: grandTotal > 0 ? grandTotal : taxableAmount + totalTax, interstate: !!isInterstate,
              rows: billTotals ? billTotals.rows : null,
            });
          }} />
      )}
      <style dangerouslySetInnerHTML={{ __html: `
        .inv-theme-modern  { --inv: #2563EB; }
        .inv-theme-emerald { --inv: #0F766E; }
        .inv-theme-bold    { --inv: #111827; }
        .inv-theme-modern  [class*="border-slate-900"],
        .inv-theme-emerald [class*="border-slate-900"] { border-color: var(--inv) !important; }
        .inv-theme-modern .inv-title, .inv-theme-emerald .inv-title { color: var(--inv); }
        .inv-theme-bold .inv-title {
          background: var(--inv) !important; color: #fff !important;
          -webkit-print-color-adjust: exact; print-color-adjust: exact;
        }
        .inv-theme-bold .inv-title [class*="text-slate-500"] { color: rgba(255,255,255,.75) !important; }
      ` }} />
      
      {/* Action bar (web redesign, approved invoices-06). Hidden in print. */}
      {!previewMode && (
      <div className="print-hidden print:hidden w-full flex items-center gap-2.5 px-[18px] py-3 bg-surface border-b border-sep text-ink">
        <button type="button" onClick={onClose} aria-label="Close" title="Close"
          className="m-press grid h-8 w-8 shrink-0 place-items-center rounded-xl bg-well text-ink-2 hover:bg-[#E8E8E7]">
          <X size={14} />
        </button>
        <div className="min-w-0">
          <h2 className="truncate font-tight text-[16px] font-semibold tracking-[-0.01em]">
            {title ?? `Invoice ${invoice.invoice_number || ''}`}
          </h2>
          <p className="truncate text-[12px] text-mute tabular-nums">
            {subtitle ?? <>{safeClient.name}{grandTotal > 0 ? ` · ₹${grandTotal.toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 })}` : ''}</>}
          </p>
        </div>
        <span className="flex-1" />
        <div className="hidden sm:inline-flex items-center rounded-pill bg-well p-[3px] mr-1.5" aria-label="Zoom">
          <button type="button" onClick={() => handleZoom('out')} aria-label="Zoom out" className="grid h-7 w-7 place-items-center rounded-xl text-ink-2 hover:bg-surface"><ZoomOut size={14} /></button>
          <span className="min-w-[46px] text-center font-tight text-[12.5px] font-semibold tabular-nums">{zoom}%</span>
          <button type="button" onClick={() => handleZoom('in')} aria-label="Zoom in" className="grid h-7 w-7 place-items-center rounded-xl text-ink-2 hover:bg-surface"><ZoomIn size={14} /></button>
          <button type="button" onClick={() => handleZoom('reset')} aria-label="Reset zoom" title="Reset zoom" className="grid h-7 w-7 place-items-center rounded-xl text-ink-2 hover:bg-surface"><Maximize2 size={13} /></button>
        </div>
        {onToggleMode && (
          <button type="button" onClick={onToggleMode}
            className="m-press inline-flex h-9 items-center gap-2 whitespace-nowrap rounded-pill bg-well px-4 font-tight text-[13px] font-semibold text-ink hover:bg-[#E8E8E7]">
            POS receipt
          </button>
        )}
        {onShare && (
          <button type="button" onClick={() => onShare('whatsapp')}
            className="m-press inline-flex h-9 items-center gap-[7px] whitespace-nowrap rounded-pill bg-[#1FA855] px-4 font-tight text-[13px] font-semibold text-white hover:bg-[#1a934a]">
            <Share2 size={15} /> <span className="hidden md:inline">Share on WhatsApp</span>
          </button>
        )}
        <button type="button" onClick={onPrint}
          className="m-press inline-flex h-9 items-center gap-[7px] whitespace-nowrap rounded-pill bg-ink px-4 font-tight text-[13px] font-semibold text-white hover:bg-[#2A2F35]">
          <Printer size={15} /> {printLabel}
        </button>
      </div>
      )}

      {/* Invoice Container */}
      <div className={previewMode
        ? 'w-full flex justify-center overflow-hidden'
        : 'flex-1 w-full overflow-y-auto px-4 pt-[26px] pb-12 flex justify-center print:p-0 print:overflow-visible no-scrollbar'}>
        <div 
          id="invoice-print-area"
          style={{ transform: `scale(${zoom / 100})`, transformOrigin: 'top center' }}
          className={`inv-sheet inv-theme-${invTheme} w-[210mm] min-h-[297mm] bg-white shadow-2xl ${isModel ? 'p-0 print:p-0' : 'p-[12mm] print:p-[10mm]'} flex flex-col text-slate-900 transition-all duration-300 print:shadow-none print:transform-none print:w-full print:min-h-0`}
        >
          
          {isModel ? (
            <InvoiceModel model={invTheme} invoice={invoice} business={safeBusiness} client={client || null}
              printPrefs={printPrefs} overrides={{ opts: optsOverride, texts: textsOverride, accent: accentOverride }} />
          ) : AltLayout ? (
            <AltLayout d={layoutD} texts={docTexts} editable={previewMode && editable} onEdit={onEditText} opts={invOpts} accent={invAccent} />
          ) : (
          <>
          {/* Standardized compact GST invoice */}
          <div className="border-2 border-slate-900">
            {/* Title */}
            <div className="inv-title text-center py-2 border-b-2 border-slate-900">
              <div className="text-[13px] font-bold tracking-[0.3em] uppercase">Tax Invoice</div>
              <div className="text-[9px] text-slate-500 uppercase tracking-widest">Original for Recipient</div>
            </div>

            {/* Business + Invoice meta */}
            <div className="grid grid-cols-[1.6fr_1fr] border-b border-slate-900">
              <div className="p-3 border-r border-slate-900">
                <div className="flex items-start gap-3">
                  {invOpts.logo && safeBusiness.logo_url ? (
                    <img src={safeBusiness.logo_url} alt="" className="h-10 object-contain" />
                  ) : null}
                  <div className="flex-1">
                    <div className="text-[15px] font-bold uppercase leading-tight">{safeBusiness.name || 'Business Name'}</div>
                    {safeBusiness.address && <div className="text-[10px] text-slate-700 leading-snug mt-0.5">{safeBusiness.address}</div>}
                    <div className="text-[10px] mt-1 flex flex-wrap gap-x-3 gap-y-0.5">
                      {invOpts.phone && safeBusiness.phone && <span><span className="text-slate-500">Ph:</span> {safeBusiness.phone}</span>}
                      {safeBusiness.email && <span><span className="text-slate-500">Email:</span> {safeBusiness.email}</span>}
                    </div>
                    <div className="text-[10px] mt-1 flex flex-wrap gap-x-3 gap-y-0.5">
                      {invOpts.gstin && <span><span className="text-slate-500">GSTIN:</span> <b>{safeBusiness.gst_no || 'URD'}</b></span>}
                      {safeBusiness.state && <span><span className="text-slate-500">State:</span> <b>{safeBusiness.state}{safeBusiness.state_code ? ` (${safeBusiness.state_code})` : ''}</b></span>}
                      {safeBusiness.pan_no && <span><span className="text-slate-500">PAN:</span> <b>{safeBusiness.pan_no}</b></span>}
                    </div>
                  </div>
                </div>
              </div>
              <div className="p-3 text-[10px] grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 self-center">
                <span className="text-slate-500">Invoice No</span><span className="font-bold text-right">#{invoice.invoice_number}</span>
                {/* Time comes from created_at — invoice_date is date-only. Shown
                    beside the date rather than as its own row, so it reads as
                    one fact and the block keeps its height. */}
                <span className="text-slate-500">Invoice Date</span>
                <span className="font-bold text-right">
                  {formatDate(invoice.invoice_date)}
                  {formatTime(invoice.created_at) && (
                    <span className="font-normal text-slate-500"> · {formatTime(invoice.created_at)}</span>
                  )}
                </span>
                <span className="text-slate-500">Due Date</span><span className="font-bold text-right">{formatDate(invoice.due_date || invoice.invoice_date)}</span>
                <span className="text-slate-500">Supply Type</span><span className="font-bold text-right">{(invoice.is_interstate || invoice.isInterstate) ? 'Inter-State' : 'Intra-State'}</span>
                {safeClient.state && <><span className="text-slate-500">Place of Supply</span><span className="font-bold text-right">{safeClient.state}</span></>}
              </div>
            </div>

            {/* Bill To + Ship To */}
            <div className="grid grid-cols-2 border-b border-slate-900">
              <div className="p-3 border-r border-slate-900">
                <div className="text-[9px] font-bold uppercase tracking-widest text-slate-500 mb-1">Bill To</div>
                <div className="text-[11px] font-bold">{safeClient.name}</div>
                {invOpts.clientAddr && safeClient.address && <div className="text-[10px] text-slate-700 leading-snug mt-0.5">{safeClient.address}</div>}
                <div className="text-[10px] mt-1 space-y-0.5">
                  {invOpts.phone && clientPhone(safeClient) && <div><span className="text-slate-500">Ph:</span> {clientPhone(safeClient)}</div>}
                  {safeClient.state && <div><span className="text-slate-500">State:</span> <b>{safeClient.state}</b></div>}
                  <div><span className="text-slate-500">GSTIN:</span> <b>{safeClient.gst_no || safeClient.gstin || 'URD'}</b></div>
                </div>
              </div>
              <div className="p-3">
                <div className="text-[9px] font-bold uppercase tracking-widest text-slate-500 mb-1">Ship To</div>
                <div className="text-[11px] font-bold">{safeClient.name}</div>
                {safeClient.address && <div className="text-[10px] text-slate-700 leading-snug mt-0.5">{safeClient.address}</div>}
                {safeClient.state && <div className="text-[10px] mt-1"><span className="text-slate-500">State:</span> <b>{safeClient.state}</b></div>}
              </div>
            </div>

            {/* Line items.
                The column SET is still written out below rather than mapped
                from the registry: this is a GST tax invoice and its cells
                carry per-line borders and widths the compact layouts do not.
                What DOES come from the registry is the arithmetic -- the
                colspans below used to be literals (`interstate ? 8 : 9`,
                `hsn ? 5 : 4`) that whoever added a column had to re-derive
                correctly or the totals row would slide one cell out of line
                on a printed tax document. */}
            <table className="w-full border-collapse text-[10px]">
              <thead>
                <tr className="bg-slate-100 border-b border-slate-900">
                  <th className="py-1.5 px-1 border-r border-slate-900 text-center w-8">#</th>
                  <th className="py-1.5 px-2 border-r border-slate-900 text-left">Description</th>
                  {invOpts.hsn && <th className="py-1.5 px-1 border-r border-slate-900 text-center w-16">HSN/SAC</th>}
                  <th className="py-1.5 px-1 border-r border-slate-900 text-right w-12">Qty</th>
                  <th className="py-1.5 px-1 border-r border-slate-900 text-right w-20">Rate</th>
                  <th className="py-1.5 px-1 border-r border-slate-900 text-right w-20">Taxable</th>
                  <th className="py-1.5 px-1 border-r border-slate-900 text-center w-10">GST%</th>
                  {(invoice.is_interstate || invoice.isInterstate) ? (
                    <th className="py-1.5 px-1 border-r border-slate-900 text-right w-20">IGST</th>
                  ) : (
                    <>
                      <th className="py-1.5 px-1 border-r border-slate-900 text-right w-20">CGST</th>
                      <th className="py-1.5 px-1 border-r border-slate-900 text-right w-20">SGST</th>
                    </>
                  )}
                  <th className="py-1.5 px-1 text-right w-24">Amount</th>
                </tr>
              </thead>
              <tbody>
                {items.map((item, idx) => {
                  const qty = parseFloat(item.qty || 0);
                  const rate = parseFloat(item.rate || 0);
                  const taxable = parseFloat(item.taxable ?? qty * rate);
                  const totalTaxItem = parseFloat(item.taxAmount || 0);
                  const halvesI = splitGst(totalTaxItem);
                  // A discounted bill's line (billLines) carries its own halves,
                  // apportioned so the columns add up to the totals.
                  const cgstI = (invoice.is_interstate || invoice.isInterstate) ? 0 : (billLines ? item.cgst : halvesI.cgst);
                  const sgstI = (invoice.is_interstate || invoice.isInterstate) ? 0 : (billLines ? item.sgst : halvesI.sgst);
                  const igstI = (invoice.is_interstate || invoice.isInterstate) ? (billLines ? item.igst : totalTaxItem) : 0;
                  return (
                    <tr key={idx} className="border-b border-slate-200">
                      <td className="py-1 px-1 border-r border-slate-200 text-center">{idx + 1}</td>
                      <td className="py-1 px-2 border-r border-slate-200">
                        <div className="font-semibold">{item.name}</div>
                        {invOpts.desc && item.sku && <div className="text-[9px] text-slate-500">SKU: {item.sku}</div>}
                      </td>
                      {invOpts.hsn && <td className="py-1 px-1 border-r border-slate-200 text-center">{item.hsn_code || '—'}</td>}
                      <td className="py-1 px-1 border-r border-slate-200 text-right">{qty}<span className="text-slate-400 text-[9px] ml-0.5">{item.unit?.toUpperCase() || 'PCS'}</span></td>
                      <td className="py-1 px-1 border-r border-slate-200 text-right">{rate.toFixed(2)}</td>
                      <td className="py-1 px-1 border-r border-slate-200 text-right">{taxable.toFixed(2)}</td>
                      <td className="py-1 px-1 border-r border-slate-200 text-center">{item.taxRate}%</td>
                      {(invoice.is_interstate || invoice.isInterstate) ? (
                        <td className="py-1 px-1 border-r border-slate-200 text-right">{igstI.toFixed(2)}</td>
                      ) : (
                        <>
                          <td className="py-1 px-1 border-r border-slate-200 text-right">{cgstI.toFixed(2)}</td>
                          <td className="py-1 px-1 border-r border-slate-200 text-right">{sgstI.toFixed(2)}</td>
                        </>
                      )}
                      <td className="py-1 px-1 text-right font-semibold">{parseFloat(item.total || 0).toFixed(2)}</td>
                    </tr>
                  );
                })}
                {/* Empty spacers — screen only */}
                {Array.from({ length: emptyRowsNeeded }).map((_, i) => (
                  <tr key={`empty-${i}`} className="print-empty-row border-b border-slate-100">
                    <td className="py-3 px-1 border-r border-slate-100">&nbsp;</td>
                    <td colSpan={columnCount(GST_INVOICE_COLUMNS, colCtx) - 1}>&nbsp;</td>
                  </tr>
                ))}
                {/* Totals row */}
                <tr className="bg-slate-50 border-t-2 border-slate-900 font-bold">
                  <td className="py-1.5 px-1 border-r border-slate-900 text-right" colSpan={spanOf(GST_INVOICE_COLUMNS, colCtx, 'taxable')}>TOTAL</td>
                  <td className="py-1.5 px-1 border-r border-slate-900 text-right">{parseFloat(billLines ? billTotals.taxable : taxableAmount).toFixed(2)}</td>
                  <td className="py-1.5 px-1 border-r border-slate-900"></td>
                  {(invoice.is_interstate || invoice.isInterstate) ? (
                    <td className="py-1.5 px-1 border-r border-slate-900 text-right">{parseFloat(billLines ? billTotals.igst : igstAmount).toFixed(2)}</td>
                  ) : (
                    <>
                      <td className="py-1.5 px-1 border-r border-slate-900 text-right">{parseFloat(billLines ? billTotals.cgst : cgstAmount).toFixed(2)}</td>
                      <td className="py-1.5 px-1 border-r border-slate-900 text-right">{parseFloat(billLines ? billTotals.sgst : sgstAmount).toFixed(2)}</td>
                    </>
                  )}
                  <td className="py-1.5 px-1 text-right">{parseFloat(grandTotal).toFixed(2)}</td>
                </tr>
              </tbody>
            </table>

            {/* Amount in words + totals block */}
            <div className="grid grid-cols-[1.3fr_1fr] border-t border-slate-900">
              <div className="p-3 border-r border-slate-900 text-[10px]">
                {invOpts.words && (
                <div className="mb-2">
                  <span className="text-slate-500 font-bold uppercase">Amount in Words: </span>
                  <span className="font-bold">{amountToWords(grandTotal > 0 ? grandTotal : taxableAmount + totalTax)}</span>
                </div>
                )}
                {/* HSN tax summary */}
                {items.length > 0 && (
                  <div className="mt-2">
                    <div className="text-[9px] font-bold uppercase tracking-widest text-slate-500 mb-1">HSN / Tax Summary</div>
                    <table className="w-full text-[9px] border border-slate-400">
                      <thead className="bg-slate-50">
                        <tr>
                          <th className="px-1 py-0.5 border-r border-slate-400 text-left">HSN</th>
                          <th className="px-1 py-0.5 border-r border-slate-400 text-right">Taxable</th>
                          <th className="px-1 py-0.5 border-r border-slate-400 text-right">Rate</th>
                          {(invoice.is_interstate || invoice.isInterstate) ? (
                            <th className="px-1 py-0.5 text-right">IGST</th>
                          ) : (
                            <>
                              <th className="px-1 py-0.5 border-r border-slate-400 text-right">CGST</th>
                              <th className="px-1 py-0.5 text-right">SGST</th>
                            </>
                          )}
                        </tr>
                      </thead>
                      <tbody>
                        {(() => {
                          const groups = {};
                          items.forEach(it => {
                            const k = it.hsn_code || '—';
                            // HSN summary respects tax_mode — use the
                            // already-derived taxable (inclusive: backed
                            // out of rate; exclusive: qty*rate).
                            const tx = parseFloat(it.taxable || 0);
                            // The line's own rate (0 is a real rate), never 18%.
                            const tr = Number(it.taxRate) || 0;
                            if (!groups[k]) groups[k] = { hsn: k, taxable: 0, rate: tr, cgst: 0, sgst: 0, igst: 0 };
                            groups[k].taxable += tx;
                            if (billLines) {
                              // A discounted bill: the line's own figures after
                              // its share of the discount, which add up to the totals.
                              groups[k].cgst += it.cgst;
                              groups[k].sgst += it.sgst;
                              groups[k].igst += it.igst;
                            } else if (invoice.is_interstate || invoice.isInterstate) {
                              groups[k].igst += tx * tr / 100;
                            } else {
                              groups[k].cgst += tx * tr / 200;
                              groups[k].sgst += tx * tr / 200;
                            }
                          });
                          return Object.values(groups).map((g, i) => (
                            <tr key={i} className="border-t border-slate-300">
                              <td className="px-1 py-0.5 border-r border-slate-400">{g.hsn}</td>
                              <td className="px-1 py-0.5 border-r border-slate-400 text-right">{g.taxable.toFixed(2)}</td>
                              <td className="px-1 py-0.5 border-r border-slate-400 text-right">{g.rate}%</td>
                              {(invoice.is_interstate || invoice.isInterstate) ? (
                                <td className="px-1 py-0.5 text-right">{g.igst.toFixed(2)}</td>
                              ) : (
                                <>
                                  <td className="px-1 py-0.5 border-r border-slate-400 text-right">{g.cgst.toFixed(2)}</td>
                                  <td className="px-1 py-0.5 text-right">{g.sgst.toFixed(2)}</td>
                                </>
                              )}
                            </tr>
                          ));
                        })()}
                      </tbody>
                    </table>
                  </div>
                )}
              </div>
              <div className="p-3 text-[11px]">
                {billTotals ? billTotals.rows.map((r) => (
                  <Totals key={r.key} k={r.label} v={`${r.sign === '-' ? '- ' : ''}₹${f2(r.amount)}`} />
                )) : (
                <>
                <Totals k="Subtotal" v={`₹${f2(taxableAmount)}`} />
                {totalTax > 0 && (
                  (invoice.is_interstate || invoice.isInterstate) ? (
                    <Totals k={gstLabel('IGST', 1)} v={`₹${f2(igstAmount)}`} />
                  ) : (
                    <>
                      <Totals k={gstLabel('CGST', 2)} v={`₹${f2(cgstAmount)}`} />
                      <Totals k={gstLabel('SGST', 2)} v={`₹${f2(sgstAmount)}`} />
                    </>
                  )
                )}
                </>
                )}
                {!billTotals && roundOff !== 0 && <Totals k="Round Off" v={`₹${parseFloat(roundOff).toFixed(2)}`} />}
                {invOpts.partyBalance && Math.abs(outstandingBalance) > 0.004 && (
                  <>
                    <Totals k="Previous Balance" v={`₹${parseFloat(outstandingBalance).toFixed(2)}`} />
                    <Totals k="Current Balance" v={`₹${(parseFloat(outstandingBalance) + (grandTotal > 0 ? grandTotal : taxableAmount + totalTax)).toFixed(2)}`} />
                  </>
                )}
                <div className="flex justify-between items-center mt-1 pt-1 border-t-2 border-slate-900">
                  <span className="text-[12px] font-bold uppercase">Grand Total</span>
                  <span className="text-[14px] font-black">₹{parseFloat(grandTotal > 0 ? grandTotal : taxableAmount + totalTax).toLocaleString('en-IN', { minimumFractionDigits: 2 })}</span>
                </div>
                {paidAmount > 0 && (
                  <>
                    <Totals k="Received" v={`₹${parseFloat(paidAmount).toFixed(2)}`} />
                    <Totals k="Balance Due" v={`₹${(parseFloat(grandTotal) - parseFloat(paidAmount)).toFixed(2)}`} bold />
                  </>
                )}
              </div>
            </div>

            {/* Bank / UPI + Terms + Signature */}
            <div className="grid grid-cols-[1.3fr_1fr] border-t border-slate-900">
              <div className="p-3 border-r border-slate-900 text-[10px]">
                <div className="flex gap-3">
                  <div className="flex-1">
                    {invOpts.bank && (<>
                    <div className="text-[9px] font-bold uppercase tracking-widest text-slate-500 mb-1">Bank / UPI</div>
                    <div className="space-y-0.5">
                      {safeBusiness.bank_name && <div><span className="text-slate-500">Bank:</span> <b>{safeBusiness.bank_name}</b></div>}
                      {safeBusiness.account_no && <div><span className="text-slate-500">A/C:</span> <b>{safeBusiness.account_no}</b></div>}
                      {safeBusiness.ifsc_code && <div><span className="text-slate-500">IFSC:</span> <b className="uppercase">{safeBusiness.ifsc_code}</b></div>}
                      {safeBusiness.upi_id && <div><span className="text-slate-500">UPI:</span> <b>{safeBusiness.upi_id}</b></div>}
                    </div>
                    </>)}
                  </div>
                  {(() => {
                    // QR shows only when bill_settings.show_upi_invoice is
                    // ON (defaults true), UPI ID is set, and there is an
                    // outstanding balance. PAID invoices hide the QR;
                    // partial-paid use the balance, not gross.
                    const billSettings = safeBusiness.bill_settings || {};
                    const showQr = (billSettings.show_upi_invoice ?? true) && invOpts.upiQr;
                    if (!showQr || !safeBusiness.upi_id) return null;
                    const due = Math.max(0, +(grandTotal - paidAmount).toFixed(2));
                    if (invoice.payment_status === 'PAID' || due <= 0) return null;
                    const upiUri =
                      `upi://pay?pa=${safeBusiness.upi_id}` +
                      `&pn=${encodeURIComponent(safeBusiness.name || '')}` +
                      `&am=${due.toFixed(2)}&cu=INR` +
                      `&tn=${encodeURIComponent('Invoice ' + (invoice.invoice_number || ''))}`;
                    return (
                      <div className="shrink-0">
                        <QRCodeSVG value={upiUri} size={70} level="M" includeMargin={false} />
                        <div className="text-[8px] text-center text-slate-500 mt-0.5">
                          Scan ₹{due.toFixed(2)}
                        </div>
                      </div>
                    );
                  })()}
                </div>
                <div className="mt-3">
                  <div className="text-[9px] font-bold uppercase tracking-widest text-slate-500 mb-1">Terms & Conditions</div>
                  <ol className="list-decimal pl-4 space-y-0.5 text-[10px] text-slate-700">
                    {safeBusiness.invoice_terms ? (
                      safeBusiness.invoice_terms.split('\n').filter(t => t.trim()).slice(0, 4).map((term, i) => (
                        <li key={i}>{term}</li>
                      ))
                    ) : (
                      <>
                        <li>Goods once sold will not be taken back.</li>
                        <li>All disputes subject to {safeBusiness.state || 'local'} jurisdiction.</li>
                        <li>E. & O.E.</li>
                      </>
                    )}
                  </ol>
                </div>
              </div>
              <div className="p-3 flex flex-col justify-between text-[10px]">
                <div>
                  {/* The number this invoice is filed under, scannable. Sits
                      with the declaration rather than in the header: the header
                      already prints it as text, and a second copy up there
                      reads as decoration. Down here it is the thing you scan
                      when the paper comes back. */}
                  {invOpts.barcode && (invoice?.invoice_number || invoice?.id) && (
                    <div className="mb-2">
                      <BillBarcode
                        value={invoice.invoice_number || invoice.id}
                        width={1.3}
                        height={30}
                        fontSize={9}
                      />
                    </div>
                  )}
                  <div className="text-[9px] font-bold uppercase tracking-widest text-slate-500 mb-1">Declaration</div>
                  <div className="text-slate-700 leading-snug">We declare that this invoice shows the actual price of the goods described and that all particulars are true and correct.</div>
                </div>
                {invOpts.sign && (
                <div className="text-right mt-8">
                  <div className="font-bold">For {safeBusiness.name || 'Business'}</div>
                  {safeBusiness.signature_url
                    ? <img src={safeBusiness.signature_url} alt="" className="h-12 object-contain inline-block" />
                    : <div className="h-12" />}
                  <div className="border-t border-slate-900 pt-1 inline-block min-w-[55mm] text-center">
                    <span className="text-[10px] font-bold">Authorised Signatory</span>
                  </div>
                </div>
                )}
              </div>
            </div>
          </div>
          <CustomFields fields={customFields} className="mt-2 flex flex-wrap gap-x-4 [&>div]:inline" />
          {/* Classic footer note (customizable) */}
          <div className="text-center text-[9px] text-slate-500 mt-2">
            <Editable on={previewMode && editable} value={docTexts.invFooter} onChange={v => onEditText?.('invFooter', v)} />
          </div>
          </>
          )}
        </div>
      </div>

      <style>{`
        @media print {
          @page { size: A4; margin: 12mm 10mm; }
          html, body {
            background: white !important;
            margin: 0 !important;
            padding: 0 !important;
            -webkit-print-color-adjust: exact !important;
            print-color-adjust: exact !important;
          }
          /* Empty filler rows are screen-only; dynamic page at print */
          #invoice-template-portal .print-empty-row { display: none !important; }
          /* Keep logical blocks from splitting across pages */
          #invoice-print-area table { page-break-inside: auto; }
          #invoice-print-area tr { page-break-inside: avoid; page-break-after: auto; }
          #invoice-print-area thead { display: table-header-group; }
          #invoice-print-area tfoot { display: table-footer-group; }
          /* Kill app root + every other body child — only this portal prints */
          body > *:not(#invoice-template-portal) { display: none !important; }
          #invoice-template-portal {
            position: static !important;
            inset: auto !important;
            background: #fff !important;
            backdrop-filter: none !important;
            -webkit-backdrop-filter: none !important;
            overflow: visible !important;
            padding: 0 !important;
            margin: 0 !important;
            display: block !important;
            height: auto !important;
          }
          #invoice-template-portal .print\\:hidden,
          #invoice-template-portal .print-hidden {
            display: none !important;
          }
          /* Flatten flex shell so the sheet renders in normal flow */
          #invoice-template-portal,
          #invoice-template-portal > div,
          #invoice-template-portal > div > div {
            flex: initial !important;
            display: block !important;
            overflow: visible !important;
            padding: 0 !important;
            margin: 0 !important;
            width: 100% !important;
            height: auto !important;
            max-height: none !important;
          }
          #invoice-print-area {
            transform: none !important;
            box-shadow: none !important;
            margin: 0 !important;
            width: 100% !important;
            min-height: 0 !important;
            height: auto !important;
            padding: 0 !important;
          }
          div[style*="background: #7c3aed"],
          div[style*="background: rgb(124, 58, 237)"] {
             background-color: #7c3aed !important;
             color-adjust: exact;
          }
        }
        
        .animate-fade-in {
          animation: fadeIn 0.3s ease-out forwards;
        }
        
        @keyframes fadeIn {
          from { opacity: 0; transform: translateY(10px); }
          to { opacity: 1; transform: translateY(0); }
        }

        /* Hide scrollbars for the invoice viewer */
        .no-scrollbar::-webkit-scrollbar {
          display: none;
        }
        .no-scrollbar {
          -ms-overflow-style: none;
          scrollbar-width: none;
        }
      `}</style>
    </div>
  );
  return previewMode ? tree : createPortal(tree, document.body);
};

export default InvoiceTemplate;
