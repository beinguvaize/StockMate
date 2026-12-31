/**
 * /embed/payqr  — customer-facing UPI payment QR.
 *
 * Built for a dual-monitor POS: the cashier opens this in a popup and
 * drags it to the customer-facing screen. The customer scans and pays.
 *
 * Stateless + auth-free: everything it needs comes from the query
 * string, so it renders instantly and never touches Supabase.
 *   ?pa=<upi-vpa>&pn=<merchant>&am=<amount>&tn=<note>&cur=<symbol>
 *
 * The cashier still confirms receipt on the main screen (the QR here
 * is display-only — it cannot mark a sale paid).
 */
import React, { useEffect, useState } from 'react';
import { useSearchParams } from 'react-router-dom';
import { QRCodeSVG } from 'qrcode.react';

const PayQrScreen = () => {
  const [p] = useSearchParams();
  // What the till has sent since this window opened, over the address.
  const [told, setTold] = useState({});
  useEffect(() => {
    const till = window.opener;
    if (!till) return undefined;
    const hear = (e) => {
      if (e.origin !== window.location.origin || e.source !== till || e.data?.type !== 'payqr') return;
      setTold((was) => ({ ...was, ...e.data }));
    };
    window.addEventListener('message', hear);
    till.postMessage({ type: 'payqr-ready' }, window.location.origin);
    return () => window.removeEventListener('message', hear);
  }, []);

  const pick = (k, fallback = '') => told[k] ?? (p.get(k) || fallback);
  const pa  = pick('pa');
  const pn  = pick('pn', 'Merchant');
  const am  = pick('am', '0');
  const tn  = pick('tn');
  const cur = pick('cur', '₹');

  const amount = Number(am) || 0;
  const upiUri =
    `upi://pay?pa=${pa}` +
    `&pn=${encodeURIComponent(pn)}` +
    `&am=${amount.toFixed(2)}&cu=INR` +
    (tn ? `&tn=${encodeURIComponent(tn)}` : '');

  if (!(amount > 0)) {
    return (
      <div style={{ display: 'flex', minHeight: '100vh', flexDirection: 'column', alignItems: 'center', justifyContent: 'center', gap: 12, background: '#fff', fontFamily: 'system-ui' }}>
        <div style={{ fontSize: 28, fontWeight: 800, color: '#111827' }}>{pn}</div>
        <div style={{ fontSize: 16, color: '#6b7280' }}>Nothing to pay right now</div>
      </div>
    );
  }

  if (!pa) {
    return (
      <div style={{ display: 'flex', minHeight: '100vh', alignItems: 'center', justifyContent: 'center', fontFamily: 'system-ui', color: '#b91c1c' }}>
        No UPI ID configured. Add one in Settings.
      </div>
    );
  }

  return (
    <div style={{
      minHeight: '100vh', background: '#fff', display: 'flex',
      flexDirection: 'column', alignItems: 'center', justifyContent: 'center',
      gap: 24, fontFamily: 'system-ui, sans-serif', padding: 32,
    }}>
      <div style={{ fontSize: 28, fontWeight: 800, color: '#111827' }}>{pn}</div>
      <div style={{ fontSize: 18, color: '#6b7280', letterSpacing: 2, textTransform: 'uppercase' }}>
        Scan to pay
      </div>
      <div style={{ padding: 28, border: '4px solid #111827', borderRadius: 28 }}>
        {/* Large QR — sized off the smaller viewport edge so it fills a
            customer-facing monitor without overflowing. */}
        <QRCodeSVG value={upiUri} size={Math.min(440, 70 * 6)} level="M" includeMargin={false} />
      </div>
      <div style={{ fontSize: 56, fontWeight: 900, color: '#111827', letterSpacing: -1 }}>
        {cur}{amount.toLocaleString('en-IN', { minimumFractionDigits: 2 })}
      </div>
      <div style={{ fontSize: 16, color: '#6b7280' }}>
        UPI: <b style={{ color: '#111827' }}>{pa}</b>
      </div>
      <div style={{ fontSize: 13, color: '#9ca3af' }}>
        PhonePe · Google Pay · Paytm · BHIM
      </div>
    </div>
  );
};

export default PayQrScreen;
