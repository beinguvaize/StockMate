import React, { useEffect, useState } from 'react';
import { NavLink } from 'react-router-dom';
import { paidPlanNotice } from '../lib/paidPlan';
import { canBuyPlan, onlinePaymentSwitchedOff } from '../lib/billing';
import { onlinePaymentAvailable } from '../lib/razorpayCheckout';

/**
 * The paid-plan notice (tenants.plan_paid_until), OWNER only: staff see no
 * payment prompts. 30 days before the end, during the grace days, and after.
 * "Renew" opens Plan & billing when online payment is open for this shop,
 * otherwise "Contact us" mails us. Wording and dates: lib/paidPlan.js.
 */
const TONE = { ENDING: 'bg-ink-primary', GRACE: 'bg-accent-signature', ENDED: 'bg-red-600' };

export default function PaidPlanBanner({ tenant, roles, basePath = '' }) {
  const notice = canBuyPlan(roles) ? paidPlanNotice(tenant) : null;
  const [payOn, setPayOn] = useState(false);
  useEffect(() => {
    if (!notice || onlinePaymentSwitchedOff()) { setPayOn(false); return undefined; }
    let live = true;
    onlinePaymentAvailable().then((ok) => { if (live) setPayOn(ok); }).catch(() => { if (live) setPayOn(false); });
    return () => { live = false; };
  }, [notice?.kind, tenant?.id]); // eslint-disable-line react-hooks/exhaustive-deps
  if (!notice) return null;
  const btn = 'text-[12px] font-bold bg-white/15 hover:bg-white/25 rounded-lg px-3 py-1.5 transition-colors';
  return (
    <div role={notice.kind === 'ENDING' ? 'status' : 'alert'} data-testid="paid-plan-banner"
      className={`${TONE[notice.kind]} text-white rounded-xl px-4 py-2.5 mb-4 flex items-center justify-between gap-3 flex-wrap`}>
      <span className="text-[13px] font-semibold">{notice.text}</span>
      {payOn
        ? <NavLink to={`${basePath}/settings`} className={btn}>Renew →</NavLink>
        : <a href={`mailto:pro@ledgr.pro?subject=Renew plan: ${tenant?.name || ''}`} className={btn}>Contact us</a>}
    </div>
  );
}
