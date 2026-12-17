import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { OPEN, PlanLockContext } from './planLockState';
import { usePlanLimits } from '../hooks/usePlanLimits';
import { useTenant } from './TenantContext';
import { useAuth } from './AuthContext';
import { canBuyPlan } from '../lib/billing';
import { onlinePaymentAvailable } from '../lib/razorpayCheckout';
import { PLAN_ENDED_EVENT, PLAN_PAID_EVENT, gateAction, planEndedError, renewedText } from '../lib/planLock';
import * as store from '../lib/planUsageStore';
import { supabase } from '../lib/supabase';
import { useLocation, useNavigate } from 'react-router-dom';
import RenewPoster, { RenewedPill } from '../components/planlock/RenewPoster';
import UpgradeDialog from '../pages/settings/UpgradeDialog';

/**
 * "Plan ended" lock on the web (server: 20270210).
 *
 * ONE shared get_plan_usage answer (lib/planUsageStore.js, read through
 * usePlanLimits) for the whole app; the lock is the server's answer, never worked out here. While it is false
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
  const [ownerName, setOwnerName] = useState(null);
  const openPoster = useCallback(() => setPosterOpen(true), []);
  const closePoster = useCallback(() => setPosterOpen(false), []);

  // When the lock is read again (lib/planUsageStore.js): after a PLAN-03
  // refusal and after a payment completes, always; when the tab comes back
  // to the front, at most once every 10 minutes. Nothing else.
  useEffect(() => {
    // Already known to be locked (a Save refused here, or by the server):
    // no new read is needed, only the poster.
    const onEnded = () => {
      if (store.getState().usage?.locked !== true) store.refresh(currentTenantId);
      setPosterOpen(true);
    };
    const onPaid = () => { store.refresh(currentTenantId); };
    const onVisible = () => { if (document.visibilityState === 'visible') store.onFocus(currentTenantId); };
    window.addEventListener(PLAN_ENDED_EVENT, onEnded);
    window.addEventListener(PLAN_PAID_EVENT, onPaid);
    document.addEventListener('visibilitychange', onVisible);
    return () => {
      window.removeEventListener(PLAN_ENDED_EVENT, onEnded);
      window.removeEventListener(PLAN_PAID_EVENT, onPaid);
      document.removeEventListener('visibilitychange', onVisible);
    };
  }, [currentTenantId]);

  // Another shop: its poster, picker and owner name go with it.
  useEffect(() => { setPosterOpen(false); setRenew(null); setOwnerName(null); }, [currentTenantId]);

  // Pages that only make new entries (deep links, bookmarks, the back button):
  // while locked they open the poster and go back to the shop's home page.
  const location = useLocation();
  const navigate = useNavigate();
  // Arriving on such a page while locked goes back; a lock that arrives while
  // someone is already on it (typed work) only opens the poster: the page
  // stays, and its Save is refused at submit (blocked()).
  const lastPath = useRef(null);
  useEffect(() => {
    const arrived = lastPath.current !== location.pathname;
    lastPath.current = location.pathname;
    if (!locked || !CREATE_ONLY.test(location.pathname)) return;
    if (arrived) navigate(location.pathname.replace(CREATE_ONLY, '/dashboard'), { replace: true });
    setPosterOpen(true);
  }, [locked, location.pathname, navigate]);

  // Staff see who can renew. Read only when a staff poster opens.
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

  // Owner poster: may we promise payment? Asked once per open; until it
  // answers (and on any failure) the poster says "Contact us".
  const [payOn, setPayOn] = useState(false);
  useEffect(() => {
    if (!posterOpen || !owner) return undefined;
    let live = true;
    onlinePaymentAvailable()
      .then((ok) => { if (live) setPayOn(!!ok); })
      .catch((e) => { console.warn('[planLock] payment availability failed:', e?.message || e); if (live) setPayOn(false); });
    return () => { live = false; };
  }, [posterOpen, owner]);

  // Renewed: the locks drop on the next read (after the payment, or when the
  // shop row's plan fields change). Say so once, briefly (frame 05).
  const wasLocked = useRef(false);
  const [renewedLine, setRenewedLine] = useState(null);
  useEffect(() => {
    if (wasLocked.current && !locked) {
      setRenewedLine(renewedText(currentTenant));
      // Back on the screen they were on, locks gone (frame 05): the renew
      // picker closes itself once the lock drops.
      setPosterOpen(false);
      setRenew(null);
    }
    wasLocked.current = locked;
  }, [locked, currentTenant]);
  // Its own timer, so a later shop-row change cannot cancel it.
  useEffect(() => {
    if (!renewedLine) return undefined;
    const t = setTimeout(() => setRenewedLine(null), 5000);
    return () => clearTimeout(t);
  }, [renewedLine]);

  const guard = useCallback((fn) => gateAction(locked, openPoster, fn), [locked, openPoster]);

  // Save-time check (W2): read the shared answer itself, not this render's
  // copy, so a form opened before the answer arrived is still caught. The
  // form is left exactly as it is; only the poster opens.
  const blocked = useCallback(() => {
    const st = store.getState();
    if (st.tenantId !== currentTenantId || st.usage?.locked !== true) return false;
    setPosterOpen(true);
    return true;
  }, [currentTenantId]);

  const held = useCallback((fn) => async (...args) => (blocked() ? { error: planEndedError() } : fn?.(...args)), [blocked]);

  const value = useMemo(() => (locked ? { locked, guard, openPoster, blocked, held, lock } : { ...OPEN, blocked, held, lock }),
    [locked, guard, openPoster, blocked, held, lock]);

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
          payOn={payOn}
          onRenew={() => { setPosterOpen(false); setRenew({ preselect: lock.lastPlan }); }}
          onCompare={() => { setPosterOpen(false); setRenew({ preselect: null }); }}
        />
      )}
      {renew && (
        <UpgradeDialog open renewing onClose={() => setRenew(null)} preselect={renew.preselect}
          title="Renew plan" reason={`Choose a plan for ${currentTenant?.name || 'your shop'}. One payment a year. The price you see is the price you pay.`} />
      )}
      {renewedLine && <RenewedPill text={renewedLine} />}
    </PlanLockContext.Provider>
  );
}
