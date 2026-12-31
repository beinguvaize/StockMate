import React, { useEffect, useState } from 'react';
import { QRCodeSVG } from 'qrcode.react';
import { ArrowUpRight } from 'lucide-react';
import { Button } from '../../../../components/ui/button';
import CopyButton from '../../../../components/motion/CopyButton';
import { formatCurrency } from '../../../../lib/utils';
import { openCustomerScreen, tellCustomerScreen } from '../../lib/payQrWindow';

/**
 * The UPI payment QR (and "Show on customer screen"). `total` is what is asked
 * for now (lib/posPayment upiAmount); nothing to ask, nothing to scan.
 */
export default function UpiQr({ accounts, paymentAccountId, businessProfile, total }) {
  const [blocked, setBlocked] = useState(false);
  // Resolve UPI ID: selected account's upi_id → global businessProfile.upi_id
  const selectedUpiAcc = paymentAccountId
    ? accounts.find(a => a.id === paymentAccountId)
    : accounts.find(a => a.type === 'UPI' && !a.deleted_at);
  const upiId = selectedUpiAcc?.upi_id || businessProfile?.upi_id;
  const merchant = businessProfile?.businessName || businessProfile?.name || 'Merchant';
  const cur = businessProfile?.currencySymbol || '₹';
  const asking = Number(total) > 0 && !!upiId;
  const am = asking ? Number(total).toFixed(2) : '';
  const note = asking ? `Sale ${formatCurrency(total)}` : '';

  // An open customer screen follows this. The pane going away (another method,
  // the bill saved, held or cleared) asks for nothing.
  useEffect(() => {
    tellCustomerScreen(am ? { pa: upiId, pn: merchant, am, tn: note, cur } : null);
    return () => tellCustomerScreen(null);
  }, [am, upiId, merchant, note, cur]);

  if (!(Number(total) > 0)) return null;
  if (!upiId) {
    return (
      <div className="mt-3 rounded-xl bg-amber-soft px-3.5 py-3 text-[12.5px] font-medium text-amber-text">
        Add a UPI ID to this account (Settings, Cash and Bank) to show a payment QR.
      </div>
    );
  }
  const upiUri =
    `upi://pay?pa=${upiId}` +
    `&pn=${encodeURIComponent(merchant)}` +
    `&am=${am}&cu=INR&tn=${encodeURIComponent(note)}`;
  return (
    <div className="m-dialog mt-3 rounded-xl border border-line p-4 flex flex-col items-center gap-2.5">
      <div className="bg-surface p-3 rounded-xl shadow-[0_0_0_1px_var(--color-line)]">
        <QRCodeSVG value={upiUri} size={150} level="M" includeMargin={false} />
      </div>
      <div className="font-tight text-[15px] font-semibold text-ink tabular-nums">
        {formatCurrency(total)}
      </div>
      <div className="text-[12px] text-body">
        UPI: <b className="font-semibold text-ink">{upiId}</b><CopyButton value={upiId} label="Copy UPI ID" size={12} className="ml-1 align-middle" />
        {selectedUpiAcc && <span className="text-mute"> · {selectedUpiAcc.name}</span>}
      </div>
      {/* The desktop app opens no second window (electron/windowOpen.cjs). */}
      {!window.electron?.isElectron && (
        <Button variant="link" size="xs" className="px-0 h-auto"
          onClick={() => setBlocked(!openCustomerScreen())}
        >
          Show on customer screen <ArrowUpRight />
        </Button>
      )}
      {blocked && (
        <div role="alert" className="text-[12px] font-medium text-amber-text text-center">
          The browser blocked the customer screen window. Allow pop-ups for this site and try again.
        </div>
      )}
    </div>
  );
}
