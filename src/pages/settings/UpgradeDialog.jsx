import React, { useEffect, useState } from 'react';
import { Sparkles, Mail } from 'lucide-react';
import { useTenant } from '../../context/TenantContext';
import { useAuth } from '../../context/AuthContext';
import { PLANS } from '../../lib/tenancy';
import { onlinePaymentSwitchedOff, canBuyPlan } from '../../lib/billing';
import { startCheckout, onlinePaymentAvailable } from '../../lib/razorpayCheckout';
import Dialog from '../../components/ui/Dialog';
import { buttonVariants, Button } from '../../components/ui/button';
import { cn } from '../../lib/utils';
import { shopDateText, switchPlanWarning } from '../../lib/paidPlan';

/**
 * Upgrade your plan (approved settings-17). Upgrades are arranged with us;
 * "Contact sales" opens the same email the old upgrade box did.
 *
 * Online payment (pay once for a year through Razorpay) shows only when the
 * server says this shop may pay (create-order availability: test keys allow
 * the BILLING_TEST_TENANTS shops only). Until then, and whenever the build sets
 * VITE_ONLINE_PAYMENT=off, this dialog is exactly what it was. The drawn
 * upgrade screens (mockups/web-redesign/upgrade.html) are not approved yet.
 */
const priceText = (p = '') => String(p).replace('/yr', ' a year');

const OFFERS = [
  ['GROWTH', 'Purchases, suppliers, payroll and reports, up to 3 users'],
  ['PRO', 'Multi-location stock, price lists, up to 5 users'],
  ['ENTERPRISE', 'Everything in Pro, API access, unlimited users'],
];

const STAGE_TEXT = {
  starting: 'Opening Razorpay…',
  open: 'Finish the payment in the Razorpay window.',
  confirming: 'Payment may have gone through, checking…',
};

export default function UpgradeDialog({ open, onClose, reason = 'Pick the plan that fits' }) {
  const { currentTenant, reloadTenant } = useTenant();
  const { currentUser } = useAuth() || {};
  const mayAsk = !onlinePaymentSwitchedOff() && canBuyPlan(currentUser?.roles);
  const [payOn, setPayOn] = useState(false);
  useEffect(() => {
    if (!open || !mayAsk) { setPayOn(false); return undefined; }
    let live = true;
    onlinePaymentAvailable().then((ok) => { if (live) setPayOn(ok); }).catch(() => { if (live) setPayOn(false); });
    return () => { live = false; };
  }, [open, mayAsk, currentTenant?.id]);
  const [busy, setBusy] = useState(null);
  const [stage, setStage] = useState(null);
  const [note, setNote] = useState(null); // { tone, text }

  const pay = async (planKey) => {
    setBusy(planKey); setNote(null);
    try {
      const r = await startCheckout(planKey, {
        onStage: setStage,
        refreshPlan: reloadTenant,
        shopName: currentTenant?.name,
        prefill: currentUser?.email ? { email: currentUser.email } : undefined,
      });
      if (r.status === 'paid') setNote({ tone: 'ok', text: `You are on ${PLANS[r.plan]?.label || r.plan}. Paid until ${r.periodEnd ? shopDateText(r.periodEnd) : 'one year from today'}.` });
      else if (r.status === 'failed') setNote({ tone: 'bad', text: `Payment not completed: ${r.message}` });
      else if (r.status === 'unconfirmed') setNote({ tone: 'warn', text: r.message });
      else if (r.status === 'error') setNote({ tone: 'bad', text: r.message });
      // 'cancelled': the customer closed the sheet; say nothing.
    } finally {
      setBusy(null); setStage(null);
    }
  };

  const current = String(currentTenant?.plan || '').toUpperCase();
  return (
    <Dialog open={open} onClose={busy ? () => {} : onClose} width={480} title="Upgrade your plan" subtitle={reason}
      footer={<>
        <Button variant="secondary" onClick={onClose} disabled={!!busy}>Close</Button>
        <a href={`mailto:pro@ledgr.pro?subject=Upgrade Request: ${currentTenant?.name || ''}`}
          className={cn(buttonVariants({ variant: payOn ? 'secondary' : 'default' }))}><Mail aria-hidden="true" />Contact sales</a>
      </>}>
      {OFFERS.filter(([id]) => payOn || id !== 'GROWTH').map(([id, blurb]) => (
        <div key={id} className="flex items-center gap-3 border-t border-sep py-3 first:border-t-0">
          <span className="grid h-[34px] w-[34px] shrink-0 place-items-center rounded-[10px] bg-tile text-ink-2"><Sparkles size={16} aria-hidden="true" /></span>
          <div className="min-w-0 flex-1">
            <b className="block font-tight text-[13.5px] font-semibold text-ink">{PLANS[id]?.label} · {priceText(PLANS[id]?.price)}</b>
            <small className="block text-[12px] text-mute">{blurb}</small>
            {payOn && id !== current && switchPlanWarning(currentTenant, id) && (
              <small className="mt-0.5 block text-[12px] text-warn">{switchPlanWarning(currentTenant, id)}</small>
            )}
          </div>
          {payOn && (
            <Button size="sm" variant={id === current ? 'secondary' : 'default'} onClick={() => pay(id)} disabled={!!busy}>
              {busy === id ? 'Paying…' : `${id === current ? 'Renew' : 'Pay'} ${PLANS[id]?.price?.replace('/yr', '')}`}
            </Button>
          )}
        </div>
      ))}
      {payOn ? (
        <>
          {stage && <p role="status" className="mt-1.5 text-[12.5px] text-ink-2">{STAGE_TEXT[stage]}</p>}
          {note && (
            <p role={note.tone === 'ok' ? 'status' : 'alert'}
              className={cn('mt-1.5 text-[12.5px]', note.tone === 'ok' ? 'text-good' : note.tone === 'warn' ? 'text-warn' : 'text-bad')}>
              {note.text}
            </p>
          )}
          <p className="mt-1.5 text-[12.5px] text-mute">Pay once for one year by UPI or card. You pay exactly the price shown; nothing is taken next year unless you pay again.</p>
        </>
      ) : (
        <p className="mt-1.5 text-[12.5px] text-mute">Upgrades are done with us for now; online payment is coming.</p>
      )}
    </Dialog>
  );
}
