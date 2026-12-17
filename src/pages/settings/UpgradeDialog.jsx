import React, { useEffect, useState } from 'react';
import { Sparkles, Mail } from 'lucide-react';
import { useTenant } from '../../context/TenantContext';
import { useAuth } from '../../context/AuthContext';
import { PLANS } from '../../lib/tenancy';
import { planRowText } from '../../lib/planLock';
import {
  onlinePaymentSwitchedOff, canBuyPlan, changeAction, quoteLines, scheduledChangeText,
  paidPeriodRunning, REFUSED_TEXT, notAppliedText,
} from '../../lib/billing';
import { startCheckout, onlinePaymentAvailable, getPlanQuote, setPlanAfterPeriod } from '../../lib/razorpayCheckout';

// The calls this dialog makes. Tests and the dev preview pass their own.
const LIVE_API = { startCheckout, onlinePaymentAvailable, getPlanQuote, setPlanAfterPeriod };
import Dialog from '../../components/ui/Dialog';
import { buttonVariants, Button } from '../../components/ui/button';
import { cn } from '../../lib/utils';
import { announcePlanPaid } from '../../lib/planLock';

/**
 * Upgrade your plan (approved settings-17). Upgrades are arranged with us;
 * "Contact sales" opens the same email the old upgrade box did.
 *
 * Online payment (pay once for a year through Razorpay) shows only when the
 * server says this shop may pay (create-order availability: test keys allow
 * the BILLING_TEST_TENANTS shops only). Until then, and whenever the build sets
 * VITE_ONLINE_PAYMENT=off, this dialog is exactly what it was. The drawn
 * upgrade screens (mockups/web-redesign/upgrade.html) are not approved yet.
 *
 * Changing plan (migration 20270181): picking a plan first shows the
 * server's breakdown (plan price, credit for time already paid, pay now,
 * valid until) and only then a Pay button. A lower plan while a paid period
 * runs is not bought: it is chosen to start when the period ends.
 */
const priceText = (p = '') => String(p).replace('/yr', ' a year');
const labelOf = (p) => PLANS[p]?.label || p;

// Row text from PLANS (lib/planLock planRowText): only what the plan has.
const OFFERS = ['GROWTH', 'PRO', 'ENTERPRISE'].map((id) => [id, planRowText(id)]);

const STAGE_TEXT = {
  starting: 'Opening Razorpay…',
  open: 'Finish the payment in the Razorpay window.',
  confirming: 'Payment may have gone through, checking…',
};

const ACTION_LABEL = {
  renew: 'Renew', upgrade: 'Upgrade', buy: 'Choose', schedule: 'Switch at end', scheduled: 'Chosen', contact: 'Contact us',
};

/**
 * The scheduled change, and the way to undo it before the date. Also used on
 * the Plan page.
 */
export function PlanChangeNote({ tenant, canChange, onUndo, busy }) {
  const line = scheduledChangeText(tenant, labelOf);
  if (!line) return null;
  return (
    <div className="flex items-center gap-3 text-[12.5px] text-ink-2">
      <p className="min-w-0 flex-1">{line}</p>
      {canChange && (
        <Button size="sm" variant="secondary" onClick={onUndo} disabled={busy}>
          Keep {labelOf(String(tenant.plan || '').toUpperCase())}
        </Button>
      )}
    </div>
  );
}

/** The server's breakdown, before paying. */
export function QuoteBreakdown({ quote }) {
  const q = quoteLines(quote, labelOf);
  if (!q) return null;
  return (
    <div className="rounded-[12px] bg-tile px-3.5 py-3">
      <dl className="grid gap-1.5 text-[13px]">
        {q.rows.map((r) => (
          <div key={r.label} className={cn('flex items-baseline justify-between gap-3', r.strong && 'border-t border-sep pt-1.5')}>
            <dt className={r.strong ? 'font-semibold text-ink' : 'text-ink-2'}>{r.label}</dt>
            <dd className={cn('tabular-nums', r.strong ? 'font-tight text-[15px] font-semibold text-ink' : 'text-ink')}>{r.value}</dd>
          </div>
        ))}
      </dl>
      {q.note && <p className="mt-2 text-[12px] text-mute">{q.note}</p>}
    </div>
  );
}

/**
 * `highlight` (e.g. 'PRO' from a locked report) marks that plan's row and,
 * when this owner can pay online and it is an upgrade or a first purchase,
 * opens its price breakdown straight away. Nothing is paid until Pay.
 */
export default function UpgradeDialog({ open, onClose, reason = 'Pick the plan that fits', title = 'Upgrade your plan', preselect = null, renewing = false, api = LIVE_API, highlight = null }) {
  const { currentTenant, reloadTenant } = useTenant();
  const { currentUser } = useAuth() || {};
  const mayAsk = !onlinePaymentSwitchedOff() && canBuyPlan(currentUser?.roles);
  const [payOn, setPayOn] = useState(false);
  useEffect(() => {
    if (!open || !mayAsk) { setPayOn(false); return undefined; }
    let live = true;
    api.onlinePaymentAvailable().then((ok) => { if (live) setPayOn(ok); }).catch(() => { if (live) setPayOn(false); });
    return () => { live = false; };
  }, [open, mayAsk, currentTenant?.id, api]);
  const [busy, setBusy] = useState(null);
  const [stage, setStage] = useState(null);
  const [note, setNote] = useState(null); // { tone, text }
  const [pick, setPick] = useState(null); // { plan, quote, loading, error }

  useEffect(() => { if (!open) { setPick(null); setNote(null); } }, [open]);
  useEffect(() => {
    if (!open || !payOn || !highlight) return;
    const a = changeAction(highlight, currentTenant);
    if (a === 'upgrade' || a === 'buy') showQuote(highlight);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open, payOn, highlight]);

  // Renew from the plan-ended poster: the last plan is picked already, so
  // its price shows at once (frame 04). Only when online payment is on.
  const preselected = React.useRef(false);
  useEffect(() => {
    if (!open) { preselected.current = false; return; }
    if (!preselect || !payOn || preselected.current) return;
    preselected.current = true;
    showQuote(preselect);
  }, [open, payOn, preselect]); // showQuote is stable enough: one call per open

  const showQuote = async (planKey) => {
    setNote(null);
    setPick({ plan: planKey, loading: true });
    try {
      const quote = await api.getPlanQuote(planKey);
      if (quote?.refused) setPick({ plan: planKey, error: REFUSED_TEXT[quote.refused] || 'This plan cannot be bought online right now.' });
      else setPick({ plan: planKey, quote });
    } catch (e) {
      console.warn('[plan] get_plan_quote failed:', e?.message || e);
      setPick({ plan: planKey, error: 'Could not get the price. Check your connection and try again.' });
    }
  };

  const changeAtEnd = async (planKey) => {
    setBusy(planKey || 'undo'); setNote(null); setPick(null);
    try {
      await api.setPlanAfterPeriod(planKey);
      await reloadTenant();
    } catch (e) {
      console.warn('[plan] set_plan_after_period failed:', e?.message || e);
      setNote({ tone: 'bad', text: e?.message || 'Could not save the change. Try again.' });
    } finally {
      setBusy(null);
    }
  };

  const pay = async (planKey) => {
    setBusy(planKey); setNote(null);
    try {
      const r = await api.startCheckout(planKey, {
        onStage: setStage,
        refreshPlan: reloadTenant,
        shopName: currentTenant?.name,
        prefill: currentUser?.email ? { email: currentUser.email } : undefined,
        expectedQuote: pick?.plan === planKey ? pick.quote : undefined,
      });
      if (r.status === 'paid') {
        // The plan-ended lock is read again at once (it drops without a reload).
        announcePlanPaid();
        setPick(null);
        setNote({ tone: 'ok', text: `You are on ${labelOf(r.plan)}. Paid until ${r.periodEnd ? new Date(r.periodEnd).toLocaleDateString('en-IN', { day: 'numeric', month: 'long', year: 'numeric' }) : 'one year from today'}.` });
      } else if (r.status === 'changed') {
        // Razorpay was not opened: show the new price first.
        try { await reloadTenant(); } catch { /* the new price is shown either way */ }
        if (r.quote) setPick({ plan: planKey, quote: r.quote });
        else setPick(null);
        setNote({ tone: 'warn', text: r.message });
      } else if (r.status === 'not_applied') {
        // Paid, but it bought nothing: the server is refunding it in full.
        setPick(null);
        try { await reloadTenant(); } catch { /* the plan shows on next load */ }
        setNote({ tone: 'warn', text: notAppliedText(r, labelOf) });
      } else if (r.status === 'failed') setNote({ tone: 'bad', text: `Payment not completed: ${r.message}` });
      else if (r.status === 'unconfirmed') setNote({ tone: 'warn', text: r.message });
      else if (r.status === 'error') setNote({ tone: 'bad', text: r.message });
      // 'cancelled': the customer closed the sheet; say nothing.
    } finally {
      setBusy(null); setStage(null);
    }
  };

  const running = paidPeriodRunning(currentTenant);
  const current = String(currentTenant?.plan || '').toUpperCase();
  const onRow = (id) => {
    const a = changeAction(id, currentTenant);
    if (a === 'schedule') return changeAtEnd(id);
    if (a === 'contact' || a === 'scheduled') return undefined;
    return showQuote(id);
  };

  return (
    <Dialog open={open} onClose={busy ? () => {} : onClose} width={480} title={title} subtitle={reason}
      footer={<>
        <Button variant="secondary" onClick={onClose} disabled={!!busy}>Close</Button>
        <a href={`mailto:pro@ledgr.pro?subject=Upgrade Request: ${currentTenant?.name || ''}`}
          className={cn(buttonVariants({ variant: payOn ? 'secondary' : 'default' }))}><Mail aria-hidden="true" />Contact sales</a>
      </>}>
      {OFFERS.filter(([id]) => payOn || renewing || id !== 'GROWTH').map(([id, blurb]) => {
        const action = payOn ? changeAction(id, currentTenant) : null;
        const picked = pick?.plan === id;
        return (
          <div key={id} data-highlight={id === highlight ? 'true' : undefined}
            className={cn('border-t border-sep py-3 first:border-t-0', preselect && picked && 'plan-sel', id === highlight && '-mx-2 rounded-[12px] bg-amber-soft/40 px-2')}>
            <div className="flex items-center gap-3">
              <span className="grid h-[34px] w-[34px] shrink-0 place-items-center rounded-[10px] bg-tile text-ink-2"><Sparkles size={16} aria-hidden="true" /></span>
              <div className="min-w-0 flex-1">
                <b className="block font-tight text-[13.5px] font-semibold text-ink">{PLANS[id]?.label} · {priceText(PLANS[id]?.price)}
                  {preselect === id && <span className="plan-last">Your last plan</span>}</b>
                <small className="block text-[12px] text-mute">{blurb}</small>
              </div>
              {payOn && !picked && action !== 'contact' && (
                <Button size="sm" variant={id === current || action === 'schedule' || action === 'scheduled' ? 'secondary' : 'default'}
                  onClick={() => onRow(id)} disabled={!!busy || action === 'scheduled'}>
                  {busy === id ? 'Saving…' : ACTION_LABEL[action]}
                </Button>
              )}
            </div>
            {picked && (
              <div className="mt-2.5 grid gap-2.5">
                {pick.loading && <p role="status" className="text-[12.5px] text-ink-2">Working out the price…</p>}
                {pick.error && <p role="alert" className="text-[12.5px] text-bad">{pick.error}</p>}
                {pick.quote && <QuoteBreakdown quote={pick.quote} />}
                <div className="flex justify-end gap-2">
                  <Button size="sm" variant="secondary" onClick={() => setPick(null)} disabled={!!busy}>Back</Button>
                  {pick.quote && (
                    <Button size="sm" onClick={() => pay(id)} disabled={!!busy}>
                      {busy === id ? 'Paying…' : `Pay ${quoteLines(pick.quote, labelOf)?.rows.find((r) => r.strong)?.value}`}
                    </Button>
                  )}
                </div>
              </div>
            )}
          </div>
        );
      })}
      {payOn ? (
        <>
          {stage && <p role="status" className="mt-1.5 text-[12.5px] text-ink-2">{STAGE_TEXT[stage]}</p>}
          {note && (
            <p role={note.tone === 'ok' ? 'status' : 'alert'}
              className={cn('mt-1.5 text-[12.5px]', note.tone === 'ok' ? 'text-good' : note.tone === 'warn' ? 'text-warn' : 'text-bad')}>
              {note.text}
            </p>
          )}
          <div className="mt-1.5 grid gap-1.5">
            <PlanChangeNote tenant={currentTenant} canChange onUndo={() => changeAtEnd(null)} busy={!!busy} />
            {running && !currentTenant?.plan_after_period && (
              <p className="text-[12.5px] text-mute">
                Stopping? Your plan runs to the end of what you paid for, then moves to Free.{' '}
                <button type="button" className="font-semibold text-ink underline-offset-2 hover:underline disabled:opacity-50"
                  onClick={() => changeAtEnd('FREE')} disabled={!!busy}>Cancel at end of period</button>
              </p>
            )}
            <p className="text-[12.5px] text-mute">Pay once for one year by UPI or card. Moving up costs only the difference for the days left. Moving down or cancelling takes effect when your paid period ends. For a full refund, ask within 7 days of paying.</p>
          </div>
        </>
      ) : (
        // Online payment is off for this shop (onlinePaymentAvailable: test keys
        // allow listed shops only, or VITE_ONLINE_PAYMENT=off): no Pay button is
        // drawn, so nothing can fail; Contact sales is the way to renew.
        <p className="mt-1.5 text-[12.5px] text-mute">{renewing ? 'Paid plans open soon. Contact us to renew.' : 'Upgrades are done with us for now; online payment is coming.'}</p>
      )}
    </Dialog>
  );
}
