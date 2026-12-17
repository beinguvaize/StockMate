/**
 * usePlanLimits — what the plan allows and what this shop has used
 * -----------------------------------------------------------------
 * Reads ONE server answer, get_plan_usage() (migration 20270207). The server
 * also enforces the limits: a refused bill or login comes back with
 * PLAN_BILL_LIMIT / PLAN_USER_LIMIT (support codes PLAN-01 / PLAN-02).
 * No client counts rows itself any more.
 *
 * Until the answer arrives (or when it fails) the limits shown are PLANS from
 * lib/tenancy for the plan in effect, and the counts are 0 with `loading` /
 * `error` saying why.
 *
 * Returns:
 *   invoiceCount    number   bills this calendar month (India), counter + invoices
 *   userCount       number   active logins
 *   maxInvoices     number   monthly bill cap (-1 = unlimited)
 *   maxUsers        number   login cap (-1 = unlimited)
 *   billsWarning    bool     80% or more of the month's bills used
 *   enforced        bool     false on Free: its 1 login / 100 bills are shown
 *                            but the server does not refuse or flag (17 Dec)
 *   canCreateInvoice()  bool
 *   canAddUser()        bool
 *   invoiceUsagePct     0–100 (null if unlimited or not enforced)
 *   userUsagePct        0–100 (null if unlimited or not enforced)
 *   billsLeft / usersLeft  number, or null if unlimited or not enforced
 *   lock            { locked, planState, planKind, endsAt, endedOn, lastPlan }
 *                   from the same answer (plan-ended lock, 20270210)
 *   planLabel       string
 */
import { useEffect, useCallback, useMemo, useSyncExternalStore } from 'react';
import * as store from '../lib/planUsageStore';
import { getPlanLimits, PLANS, effectivePlan } from '../lib/tenancy';
import { lockFromUsage } from '../lib/planLock';
import { useTenant } from '../context/TenantContext';

/** Server answer -> the hook's fields. Exported for the unit test. */
export function limitsFromUsage(usage, fallbackPlan) {
  const plan = usage?.plan || fallbackPlan;
  const fallback = getPlanLimits(plan);
  const cap = (v, dflt) => (v === null ? -1 : typeof v === 'number' ? v : dflt);
  return {
    plan,
    maxInvoices: usage ? cap(usage.bills_limit, fallback.maxInvoices) : fallback.maxInvoices,
    maxUsers: usage ? cap(usage.users_limit, fallback.maxUsers) : fallback.maxUsers,
    invoiceCount: Number(usage?.bills_used) || 0,
    userCount: Number(usage?.users_active) || 0,
    billsWarning: usage?.bills_warning === true,
    overLimitAccepted: Number(usage?.bills_over_limit_accepted) || 0,
    // null = nothing is "left" (no limit, or Free's limits are not enforced).
    billsLeft: typeof usage?.bills_left === 'number' ? usage.bills_left : null,
    usersLeft: typeof usage?.users_left === 'number' ? usage.users_left : null,
    // Free's numbers are for display only; the server says so with enforced.
    enforced: usage && typeof usage.enforced === 'boolean'
      ? usage.enforced
      : String(plan).toUpperCase() !== 'FREE',
  };
}

/**
 * fresh: true (the Plan page) reads a fresh count when the page opens, as
 * before the lock. The app-wide lock reader passes nothing: it takes the
 * shared answer and the read rules in lib/planUsageStore.js.
 */
export const usePlanLimits = ({ fresh = false } = {}) => {
  const { currentTenant, currentTenantId } = useTenant();
  // Caps follow the effective plan too, or a trial would be handed PRO's
  // modules while capped at a lower tier.
  const fallbackPlan = currentTenant ? effectivePlan(currentTenant) : 'FREE';

  const snap = useSyncExternalStore(store.subscribe, store.getState, store.getState);
  // Another shop's answer never shows: open until this shop's answer lands.
  const mine = snap.tenantId === currentTenantId ? snap : null;
  const usage = mine?.usage ?? null;
  const error = mine?.error ?? null;
  const loading = currentTenantId ? (mine ? mine.loading : true) : false;

  // Read once per shop, and again only when the shop row's plan fields change.
  const stamp = store.planStamp(currentTenant);
  useEffect(() => { store.ensure(currentTenantId, stamp); }, [currentTenantId, stamp]);
  useEffect(() => { if (fresh && currentTenantId) store.refresh(currentTenantId); }, [fresh, currentTenantId]);

  const fetchCounts = useCallback(() => store.refresh(currentTenantId), [currentTenantId]);

  const l = limitsFromUsage(usage, fallbackPlan);
  // Plan-ended lock (20270210): the server's answer only. No answer = open.
  const lock = useMemo(() => lockFromUsage(usage), [usage]);
  const planMeta = PLANS[l.plan] || PLANS.STARTER;

  const canCreateInvoice = () => !l.enforced || l.maxInvoices === -1 || l.invoiceCount < l.maxInvoices;
  const canAddUser = () => !l.enforced || l.maxUsers === -1 || l.userCount < l.maxUsers;
  // Not enforced (Free): no percentage, as the server answers (bills_pct null).
  const pct = (used, max) => (!l.enforced || max === -1 || !(max > 0) ? null : Math.min(100, Math.round((used / max) * 100)));

  return {
    loading,
    error,
    plan:            l.plan,
    planLabel:       planMeta.label,
    planPrice:       planMeta.price,
    maxInvoices:     l.maxInvoices,
    maxUsers:        l.maxUsers,
    invoiceCount:    l.invoiceCount,
    userCount:       l.userCount,
    billsWarning:    l.billsWarning,
    enforced:        l.enforced,
    overLimitAccepted: l.overLimitAccepted,
    billsLeft:       l.billsLeft,
    usersLeft:       l.usersLeft,
    canCreateInvoice,
    canAddUser,
    invoiceUsagePct: pct(l.invoiceCount, l.maxInvoices),
    userUsagePct:    pct(l.userCount,    l.maxUsers),
    lock,
    refetch:         fetchCounts,
  };
};
