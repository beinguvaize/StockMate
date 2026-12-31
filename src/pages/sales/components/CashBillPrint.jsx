import React, { useEffect } from 'react';
import { useDialogClose } from '../../../hooks/useDialogClose';
import { createPortal } from 'react-dom';
import { Printer, X } from 'lucide-react';
import POSReceipt from '../../../components/invoice/POSReceipt';
import { useTenant } from '../../../context/TenantContext';
import { slipReceipt, slipRows } from '../lib/slipSnapshot';
import { slipSettings } from '../lib/slipSettings';
import ShadowProbe from '../../../lib/rustcore/ShadowProbe';

/**
 * The slip printed right after a POS sale. It is the shop's one receipt
 * (POSReceipt, driven by bill_settings), drawn from the saved bill's snapshot
 * (../lib/slipSnapshot): nothing is read from the server, so a bill waiting
 * offline prints the same way. Its title and "Not a tax invoice" words are
 * its own (slipWords), whatever the shop calls its bill.
 * Portal'd to document.body so print CSS can isolate it from app chrome.
 */

const CashBillPrint = ({ sale, business = {}, onClose, currencySymbol = '₹', previewMode = false, autoPrint = false }) => {
  useDialogClose(onClose, { enabled: !previewMode }); // previewMode renders inline
  const { currentTenantId } = useTenant();
  const settings = slipSettings(business, currentTenantId);
  const paperMm = `${settings.paper_width}mm`;
  const { invoice, client, slip } = slipReceipt(sale);

  const handlePrint = () => window.print();

  // Print receipt on the POS saved screen (button or Ctrl+P): open the print
  // dialog straight away and close the slip when it is done, so there is no
  // receipt screen to dismiss. Nothing printed after a sale unless asked.
  useEffect(() => {
    if (!autoPrint || previewMode) return undefined;
    const done = () => onClose?.();
    window.addEventListener('afterprint', done);
    const t = setTimeout(() => window.print(), 60);
    return () => { clearTimeout(t); window.removeEventListener('afterprint', done); };
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [autoPrint]);

  const tree = (
    <div id={previewMode ? undefined : 'sale-print-portal'}
      className={previewMode
        ? 'relative flex justify-center'
        : 'fixed inset-0 z-[100] bg-black/60 backdrop-blur-sm flex items-start justify-center overflow-y-auto p-4'}>
      {/* Toolbar */}
      {!previewMode && (
      <div className="print-chrome fixed top-4 right-4 flex gap-2 z-[110]">
        <button onClick={handlePrint} className="flex items-center gap-2 px-5 py-2.5 rounded-pill bg-foreground text-background font-semibold text-xs hover:opacity-90">
          <Printer size={14} /> PRINT
        </button>
        <button onClick={onClose} className="w-10 h-10 rounded-xl bg-card border border-border flex items-center justify-center hover:bg-red-50 hover:text-red-500">
          <X size={16} />
        </button>
      </div>
      )}

      <div className={`print-sheet text-black ${previewMode ? '' : 'shadow-xl mt-20'}`}>
        {/* Rust core second opinion on the bill just saved (renders nothing). */}
        {!previewMode && sale?.id && (
          <ShadowProbe where="pos" tenantId={currentTenantId} billId={sale.id} build={(ps) => ps.slipShadow(sale, slipRows(sale))} />
        )}
        {/* The GST way is the one the bill was saved with. */}
        <POSReceipt bare invoice={invoice} client={client} slip={slip} currencySymbol={currencySymbol}
          businessProfile={{ ...business, bill_settings: settings, tax_mode: sale?.taxMode || business?.tax_mode || 'NONE' }} />
      </div>

      {!previewMode && (
      <style dangerouslySetInnerHTML={{ __html: `
        @media print {
          @page { size: ${paperMm} auto; margin: 0; }
          html, body { margin: 0 !important; padding: 0 !important; background: #fff !important; -webkit-print-color-adjust: exact !important; print-color-adjust: exact !important; }
          body > *:not(#sale-print-portal) { display: none !important; }
          #sale-print-portal { position: static !important; inset: auto !important; padding: 0 !important; margin: 0 !important; background: #fff !important; backdrop-filter: none !important; }
          #sale-print-portal .print-chrome { display: none !important; }
          #sale-print-portal, #sale-print-portal > .print-sheet {
            display: block !important;
            overflow: visible !important;
            height: auto !important;
            max-height: none !important;
          }
          #sale-print-portal .print-sheet { margin: 0 !important; box-shadow: none !important; }
          #sale-print-portal #pos-receipt-sheet {
            width: ${paperMm} !important; margin: 0 auto !important; box-shadow: none !important;
            padding: ${settings.paper_width === '58' ? '2mm' : '4mm'} !important;
          }
        }
      `}} />
      )}
    </div>
  );
  return previewMode ? tree : createPortal(tree, document.body);
};

export default CashBillPrint;
