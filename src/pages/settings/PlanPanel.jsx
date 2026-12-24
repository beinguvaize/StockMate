import React, { useEffect, useState } from 'react';
import { Check, Mail, CreditCard } from 'lucide-react';
import { useTenant } from '../../context/TenantContext';
import { useAuth } from '../../context/AuthContext';
import { onlinePaymentSwitchedOff, canBuyPlan } from '../../lib/billing';
import { onlinePaymentAvailable } from '../../lib/razorpayCheckout';
import { usePlanLimits } from '../../hooks/usePlanLimits';
import { PLANS } from '../../lib/tenancy';
import { Button } from '../../components/ui/button';
import { PanelHead, Stack, SCard, FormRow, Pill } from './parts';
import UpgradeDialog, { PlanChangeNote } from './UpgradeDialog';
import { setPlanAfterPeriod, getOpenRefunds } from '../../lib/razorpayCheckout';
import { shortDate, refundNoteText } from '../../lib/billing';
import { trialDaysLeft } from './lib/settingsLib';
import { cn } from '../../lib/utils';

/**
 * Plan & billing (approved settings-11): the plan, the trial, logins and this
 * month's bills used against the plan's limits (read only, the server's own
 * counts, usePlanLimits), and what each plan includes.
 */

export const FEATURE_LABELS = {
  gstr_export: 'GSTR export', offline_30_days: '30 days offline', price_lists: 'Price lists', wac_costing: 'WAC costing',
  multi_location_inventory: 'Multi-location stock', api_access: 'API access', white_label: 'White label', priority_support: 'Priority support',
  reports_detailed: 'Detailed reports',
};
const featureText = (f) => FEATURE_LABELS[f] || String(f).replaceAll('_', ' ');

export function planLines(p) {
  const lines = [`${(p.modules || []).length} modules`, p.maxUsers === -1 ? 'Unlimited users' : p.maxUsers === 1 ? '1 user' : `Up to ${p.maxUsers} users`];
  if (p.maxInvoices > 0) lines.push(`${p.maxInvoices.toLocaleString('en-IN')} bills a month`);
  return [...lines, ...(p.features || []).slice(0, 4).map(featureText)];
}

const splitPrice = (price = '') => {
  const [amt, per] = String(price).split('/');
  return { amt, per: per === 'yr' ? '/ year' : per ? `/ ${per}` : '' };
};

/** A count beside its limit, with a bar; the count alone when there is no limit. */
function Used({ label, used, max }) {
  const n = (v) => Number(v).toLocaleString('en-IN');
  if (!(max > 0)) return <span className="tabular-nums">{n(used)}</span>;
  const pct = Math.min(100, Math.round((used / max) * 100));
  return (
    <>
      <span className="tabular-nums">{n(used)} of {n(max)}</span>
      <div className="mt-[7px] h-1.5 max-w-[380px] overflow-hidden rounded-pill bg-well" role="progressbar" aria-valuenow={used} aria-valuemin={0} aria-valuemax={max} aria-label={label}>
        <i className={cn('block h-full rounded-pill', pct >= 80 ? 'bg-amber' : 'bg-ink-2')} style={{ width: `${pct}%` }} />
      </div>
    </>
  );
}

/** The count was not read. Never shown as 0. */
const NotRead = ({ what, onRetry, busy }) => (
  <span role="status" className="inline-flex flex-wrap items-center gap-2">
    The number of {what} could not be read.
    <Button variant="outline" size="sm" onClick={onRetry} disabled={busy}>Try again</Button>
  </span>
);

export default function PlanPanel() {
  const { currentTenant, reloadTenant } = useTenant();
  const { planLabel, userCount, maxUsers, invoiceCount, maxInvoices, userCountKnown, billCountKnown, loading, refetch } = usePlanLimits();
  const [retrying, setRetrying] = useState(false);
  const retry = async () => { setRetrying(true); try { await refetch(); } finally { setRetrying(false); } };
  const [upgrade, setUpgrade] = useState(false);
  // Online payment shows only when the server says this shop's owner may pay
  // (the same question UpgradeDialog asks); any failure means no.
  const { currentUser } = useAuth() || {};
  const mayAsk = !onlinePaymentSwitchedOff() && canBuyPlan(currentUser?.roles);
  const [payOn, setPayOn] = useState(false);
  useEffect(() => {
    if (!mayAsk) { setPayOn(false); return undefined; }
    let live = true;
    onlinePaymentAvailable().then((ok) => { if (live) setPayOn(ok); }).catch(() => { if (live) setPayOn(false); });
    return () => { live = false; };
  }, [mayAsk, currentTenant?.id]);
  // Payments that bought nothing and are being refunded (20270182). Owner
  // only; any failure just shows nothing.
  const [refundNote, setRefundNote] = useState(null);
  useEffect(() => {
    if (!canBuyPlan(currentUser?.roles)) { setRefundNote(null); return undefined; }
    let live = true;
    getOpenRefunds().then((rows) => { if (live) setRefundNote(refundNoteText(rows)); });
    return () => { live = false; };
  }, [currentUser?.roles, currentTenant?.id, currentTenant?.plan, currentTenant?.plan_paid_until]);
  const [undoing, setUndoing] = useState(false);
  const [undoError, setUndoError] = useState(null);
  const undoChange = async () => {
    setUndoing(true); setUndoError(null);
    try { await setPlanAfterPeriod(null); await reloadTenant(); }
    catch (e) {
      console.warn('[plan] undo scheduled change failed:', e?.message || e);
      setUndoError(e?.message || 'Could not undo the change. Try again.');
    } finally { setUndoing(false); }
  };
  const paidUntil = currentTenant?.status !== 'TRIAL' ? shortDate(currentTenant?.plan_paid_until) : null;
  const plan = currentTenant?.plan || 'STARTER';
  // Over a number (a plan that now includes less than the shop has): say what
  // the plan includes and what the shop has. planLabel is the plan whose
  // numbers these are.
  const loginsOver = !loading && userCountKnown !== false && maxUsers > 0 && userCount > maxUsers;
  const billsOver = !loading && billCountKnown !== false && maxInvoices > 0 && invoiceCount > maxInvoices;
  const inr = (v) => Number(v).toLocaleString('en-IN');
  const loginsHint = maxUsers === -1 ? 'This plan has no login limit.'
    : loginsOver ? `${planLabel} includes ${maxUsers} login${maxUsers === 1 ? '' : 's'}. You have ${userCount}, and they keep working. Adding another needs a plan with more logins.`
      : maxUsers > 0 ? `This plan allows ${maxUsers} login${maxUsers === 1 ? '' : 's'}.` : undefined;
  const billsHint = !(maxInvoices > 0) ? undefined
    : `${billsOver
      ? `${planLabel} includes ${inr(maxInvoices)} bills a month. You have made ${inr(invoiceCount - maxInvoices)} more this month.`
      : `This plan includes ${inr(maxInvoices)} bills a month.`} Counter bills and invoices both count.`;
  const daysLeft = trialDaysLeft(currentTenant?.trial_end_date);

  return (
    <div>
      <PanelHead title="Plan & billing" sub="Your plan, the trial, and what each plan includes." />
      <Stack>
        <SCard title="Current plan" sub="What this shop has, and how long the trial runs."
          footer={payOn
            ? <Button size="sm" onClick={() => setUpgrade(true)}><CreditCard aria-hidden="true" />Upgrade or renew</Button>
            : <Button variant="outline" size="sm" onClick={() => setUpgrade(true)}><Mail aria-hidden="true" />Contact us</Button>}>
          <FormRow label="Plan" text>
            <span className="inline-flex flex-wrap items-center gap-2">
              <b className="font-tight text-[14px] font-semibold text-ink">{PLANS[plan]?.label || plan}</b>
              {currentTenant?.status === 'TRIAL' && daysLeft != null && (
                <Pill tone="a">Trial · {daysLeft} day{daysLeft === 1 ? '' : 's'} left</Pill>
              )}
            </span>
          </FormRow>
          {paidUntil && (
            <FormRow label="Paid until" text>
              <span className="tabular-nums">{paidUntil}</span>
              {currentTenant?.plan_after_period && (
                <div className="mt-1.5">
                  <PlanChangeNote tenant={currentTenant} canChange={canBuyPlan(currentUser?.roles)} onUndo={undoChange} busy={undoing} />
                  {undoError && <p role="alert" className="mt-1 text-[12.5px] text-bad">{undoError}</p>}
                </div>
              )}
            </FormRow>
          )}
          <FormRow label="Logins used" hint={loginsHint} text>
            {loading ? '—' : userCountKnown === false
              ? <NotRead what="logins" onRetry={retry} busy={retrying} />
              : <Used label="Logins used" used={userCount} max={maxUsers} />}
          </FormRow>
          <FormRow label="Bills this month" hint={billsHint} text>
            {loading ? '—' : !(maxInvoices > 0) ? 'This plan has no bill limit.' : billCountKnown === false
              ? <NotRead what="bills" onRetry={retry} busy={retrying} />
              : <Used label="Bills this month" used={invoiceCount} max={maxInvoices} />}
          </FormRow>
          {refundNote && (
            <FormRow label="Refund" text>
              <p role="status" className="text-[12.5px] text-ink-2">{refundNote}</p>
            </FormRow>
          )}
          {payOn
            ? <FormRow label="Billing" hint="You pay once; nothing is taken next year unless you pay again." text>Pay online for one year by UPI or card.</FormRow>
            : <FormRow label="Billing" hint="Online payments are coming soon." text>Contact us to upgrade or change plans.</FormRow>}
        </SCard>

        <div className="grid gap-3 sm:grid-cols-2 xl:grid-cols-4">
          {Object.entries(PLANS).filter(([id, p]) => id !== 'STARTER' && p).map(([id, p]) => {
            const cur = id === plan;
            const { amt, per } = splitPrice(p.price);
            return (
              <section key={id} className={cn('rounded-[14px] bg-surface p-4', cur ? 'shadow-[inset_0_0_0_2px_var(--color-ink)]' : 'border border-line')}>
                <div className="flex items-center justify-between font-tight text-[13px] font-semibold text-ink">
                  {p.label}{cur && <Pill tone="ink">Current</Pill>}
                </div>
                <div className="mb-2.5 mt-1.5 font-tight text-[22px] font-semibold tracking-[-0.02em] tabular-nums text-ink">
                  {amt} {per && <small className="font-sans text-[12.5px] font-medium tracking-normal text-mute">{per}</small>}
                </div>
                <ul className="grid gap-1.5 text-[12.5px] text-ink-2">
                  {planLines(p).map((l) => (
                    <li key={l} className="flex items-start gap-[7px]"><Check size={13} className="mt-[3px] shrink-0 text-good-text" aria-hidden="true" />{l}</li>
                  ))}
                </ul>
              </section>
            );
          })}
        </div>
      </Stack>
      <UpgradeDialog open={upgrade} onClose={() => setUpgrade(false)} />
    </div>
  );
}
