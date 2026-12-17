import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { OPEN, PlanLockContext } from './planLockState';
import { usePlanLimits } from '../hooks/usePlanLimits';
import { useTenant } from './TenantContext';
import { useAuth } from './AuthContext';
import { canBuyPlan } from '../lib/billing';
import { PLANS } from '../lib/tenancy';
import { PLAN_ENDED_EVENT, gateAction } from '../lib/planLock';
import { supabase } from '../lib/supabase';
import { useLocation, useNavigate } from 'react-router-dom';
import RenewPoster from '../components/planlock/RenewPoster';
import UpgradeDialog from '../pages/settings/UpgradeDialog';

/**
 * "Plan ended" lock on the web (server: 20270210).
 *
 * ONE read of get_plan_usage (through usePlanLimits) for the whole app; the
 * lock is the server's answer, never worked out here. While it is false
 * (switch off, exempt, paid up) every hook below answers "open" and nothing
 * renders, so the screens are exactly as before.
 *
 *   const { locked, guard } = usePlanLock();
 *   <Button onClick={guard(openNew)}>New sale {locked && <LockBadge />}</Button>
 *
 * guard(fn) opens the renew poster INSTEAD of calling fn while locked: the
 * action is never started, so nothing is built or queued.
 */

// Routes whose only job is a new entry (App.jsx).
const CREATE_ONLY = /\/(bulk-add|vehicles\/van-sale)\/?$/;


export function PlanLockProvider({ children }) {
  const { currentTenant, currentTenantId } = useTenant();
  const { currentUser } = useAuth() || {};
  const limits = usePlanLimits();
  const lock = limits.lock;
  const locked = !!lock?.locked;
  const owner = canBuyPlan(currentUser?.roles);

  const [posterOpen, setPosterOpen] = useState(false);
  const [renew, setRenew] = useState(null); // null | { preselect }
  const openPoster = useCallback(() => setPosterOpen(true), []);
  const closePoster = useCallback(() => setPosterOpen(false), []);

  // A PLAN-03 refusal that still arrives (state read before the plan ended):
  // re-read and show the poster, never a raw error.
  const { refetch } = limits;
  useEffect(() => {
    const onEnded = () => { refetch?.(); setPosterOpen(true); };
    // A plan can end while the app sits open all day: re-read when the tab
    // comes back to the front (one small RPC, no polling).
    const onVisible = () => { if (document.visibilityState === 'visible') refetch?.(); };
    window.addEventListener(PLAN_ENDED_EVENT, onEnded);
    document.addEventListener('visibilitychange', onVisible);
    return () => {
      window.removeEventListener(PLAN_ENDED_EVENT, onEnded);
      document.removeEventListener('visibilitychange', onVisible);
    };
  }, [refetch]);

  // Pages that only make new entries (deep links, bookmarks, the back button):
  // while locked they open the poster and go back to the shop's home page.
  const location = useLocation();
  const navigate = useNavigate();
  useEffect(() => {
    if (!locked || !CREATE_ONLY.test(location.pathname)) return;
    navigate(location.pathname.replace(CREATE_ONLY, '/dashboard'), { replace: true });
    setPosterOpen(true);
  }, [locked, location.pathname, navigate]);

  // Staff see who can renew. Read only when a staff poster opens.
  const [ownerName, setOwnerName] = useState(null);
  useEffect(() => {
    if (!posterOpen || owner || !currentTenantId || ownerName) return undefined;
    let live = true;
    supabase.from('users').select('name').eq('tenant_id', currentTenantId)
      .contains('roles', ['OWNER']).is('deleted_at', null).limit(1).maybeSingle()
      .then(({ data, error }) => {
        if (error) console.warn('[planLock] owner name read failed:', error.message);
        if (live && data?.name) setOwnerName(data.name);
      });
    return () => { live = false; };
  }, [posterOpen, owner, currentTenantId, ownerName]);

  // Renewed: the locks drop on the next read (usePlanLimits re-reads when the
  // shop row changes after payment). Say so once, briefly (frame 05).
  const wasLocked = useRef(false);
  const [renewedLine, setRenewedLine] = useState(null);
  useEffect(() => {
    if (wasLocked.current && !locked) {
      const plan = PLANS[String(currentTenant?.plan || '').toUpperCase()]?.label;
      const till = currentTenant?.plan_paid_until
        ? new Date(currentTenant.plan_paid_until).toLocaleDateString('en-IN', { day: 'numeric', month: 'short', year: 'numeric', timeZone: 'Asia/Kolkata' })
        : null;
      setRenewedLine(plan && till ? `${plan} plan active till ${till}` : 'Your plan is active again');
      setPosterOpen(false);
      const t = setTimeout(() => setRenewedLine(null), 5000);
      wasLocked.current = locked;
      return () => clearTimeout(t);
    }
    wasLocked.current = locked;
    return undefined;
  }, [locked, currentTenant?.plan, currentTenant?.plan_paid_until]);

  const guard = useCallback((fn) => gateAction(locked, openPoster, fn), [locked, openPoster]);

  const value = useMemo(() => (locked ? { locked, guard, openPoster, lock } : { ...OPEN, lock }), [locked, guard, openPoster, lock]);

  return (
    <PlanLockContext.Provider value={value}>
      {children}
      {locked && (
        <RenewPoster
          open={posterOpen}
          onClose={closePoster}
          owner={owner}
          shopName={currentTenant?.name}
          endedOn={lock.endedOn}
          lastPlan={lock.lastPlan}
          ownerName={ownerName}
          onRenew={() => { setPosterOpen(false); setRenew({ preselect: lock.lastPlan }); }}
          onCompare={() => { setPosterOpen(false); setRenew({ preselect: null }); }}
        />
      )}
      {renew && (
        <UpgradeDialog open onClose={() => setRenew(null)} preselect={renew.preselect}
          title="Renew plan" reason={`Choose a plan for ${currentTenant?.name || 'your shop'}. One payment a year. The price you see is the price you pay.`} />
      )}
      {renewedLine && (
        <div role="status" className="fixed left-1/2 top-4 z-[220] -translate-x-1/2 rounded-full bg-good-soft px-4 py-2 text-[13px] font-semibold text-good shadow-[0_8px_24px_-12px_rgba(17,20,24,0.4)]">
          {renewedLine}
        </div>
      )}
    </PlanLockContext.Provider>
  );
}
