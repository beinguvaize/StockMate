import React, { useEffect } from 'react';
import { createPortal } from 'react-dom';
import { X, Printer } from 'lucide-react';
import { useDialogClose } from '../../hooks/useDialogClose';
import { formatDate, formatTime } from '../../lib/utils';
import { money } from '../../lib/clientView';
import { refundMethodLabel } from '../../lib/clientRefund';

/**
 * A refund slip (cash-refund mockup: "Print slip"): the thermal sheet the
 * POS receipt uses -- the same portal id, print CSS, paper width setting
 * (bill_settings.paper_width) and sheet id, so the browser's print dialog and
 * the phone's /embed print pipeline treat it exactly like a receipt.
 * `bare` renders the sheet inline (the /embed/refund route), no overlay.
 *
 *   refund   client_refunds row: id, amount, method, date, created_at, notes, return_id
 */
export default function RefundSlip({ refund, clientName = '', business = {}, onClose, bare = false }) {
  useDialogClose(onClose, { enabled: !bare });
  const pw = String(business?.bill_settings?.paper_width || '80') === '58' ? 58 : 80;
  const pwPx = pw === 58 ? 219 : 302;
  useEffect(() => {
    const style = document.createElement('style');
    style.id = 'pos-receipt-print-css';
    style.textContent = `@media print{
      @page{size:${pw}mm auto;margin:0;}
      html,body{background:white!important;margin:0!important;padding:0!important;-webkit-print-color-adjust:exact!important;print-color-adjust:exact!important;}
      body > *:not(#pos-receipt-portal){display:none!important;}
      #pos-receipt-portal{position:static!important;background:white!important;overflow:visible!important;display:block!important;padding:0!important;margin:0!important;height:auto!important;}
      #pos-receipt-portal .print-hidden{display:none!important;}
      #pos-receipt-sheet{width:${pw}mm!important;box-shadow:none!important;margin:0 auto!important;padding:${pw === 58 ? '2mm' : '4mm'}!important;}
    }`;
    document.head.appendChild(style);
    return () => { style.remove(); };
  }, [pw]);
  if (!refund) return null;

  const shop = business?.businessName || business?.name || '';
  const time = refund.created_at ? formatTime(refund.created_at) : '';
  const sheet = (
    <div id="pos-receipt-sheet" data-testid="refund-slip"
      style={{ width: pwPx, fontFamily: 'ui-monospace, Menlo, monospace', fontSize: 12, lineHeight: 1.45, color: '#111', background: '#fff', padding: 12 }}>
      {shop && <div style={{ textAlign: 'center', fontWeight: 700, fontSize: 14 }}>{shop}</div>}
      {business?.address && <div style={{ textAlign: 'center' }}>{business.address}</div>}
      {business?.phone && <div style={{ textAlign: 'center' }}>{business.phone}</div>}
      <div style={{ borderTop: '1px dashed #999', margin: '6px 0' }} />
      <div style={{ textAlign: 'center', fontWeight: 700, letterSpacing: 1 }}>REFUND SLIP</div>
      <div style={{ borderTop: '1px dashed #999', margin: '6px 0' }} />
      <Row k="Date" v={`${formatDate(refund.date)}${time ? `, ${time}` : ''}`} />
      <Row k="To" v={clientName || 'Walk-in customer'} />
      <Row k="Paid with" v={refundMethodLabel(refund.method)} />
      {refund.return_id && <Row k="For return" v={`#${String(refund.return_id).split('-').pop()}`} />}
      {refund.notes && <Row k="Note" v={refund.notes} />}
      <div style={{ borderTop: '1px dashed #999', margin: '6px 0' }} />
      <div style={{ display: 'flex', justifyContent: 'space-between', fontWeight: 700, fontSize: 14 }}>
        <span>Paid back</span><span>{money(refund.amount, '₹', { paise: 'always' })}</span>
      </div>
      <div style={{ borderTop: '1px dashed #999', margin: '6px 0' }} />
      <div style={{ fontSize: 10, color: '#555', wordBreak: 'break-all' }}>Ref {refund.id}</div>
      <div style={{ marginTop: 18, display: 'flex', justifyContent: 'space-between', fontSize: 11 }}>
        <span>Received by</span><span style={{ borderBottom: '1px solid #999', minWidth: 110 }} />
      </div>
    </div>
  );
  if (bare) return sheet;

  return createPortal(
    <div id="pos-receipt-portal" role="dialog" aria-modal="true" aria-label="Refund slip"
      className="fixed inset-0 z-[210] flex flex-col items-center overflow-auto bg-[rgba(17,20,24,0.55)] py-8">
      <div className="print-hidden mb-3 flex gap-2">
        <button type="button" onClick={() => window.print()} className="m-press inline-flex items-center gap-1.5 rounded-pill bg-amber px-4 py-2 font-tight text-[13px] font-semibold text-white"><Printer size={15} /> Print</button>
        <button type="button" onClick={onClose} className="m-press inline-flex items-center gap-1.5 rounded-pill bg-surface px-4 py-2 font-tight text-[13px] font-semibold text-ink"><X size={15} /> Close</button>
      </div>
      <div className="shadow-[0_14px_34px_-20px_rgba(17,20,24,0.6)]">{sheet}</div>
    </div>,
    document.body,
  );
}

const Row = ({ k, v }) => (
  <div style={{ display: 'flex', justifyContent: 'space-between', gap: 8 }}>
    <span>{k}</span><span style={{ textAlign: 'right' }}>{v}</span>
  </div>
);
