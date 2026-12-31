import React, { createContext, useContext, useState, useEffect, useRef } from 'react';
import { supabase } from '../lib/supabase';
import { useAuth } from './AuthContext';
import { effectivePlan, trialNotice, tenantHasModule, mayKeepPayroll } from '../lib/tenancy';
import { normalizeType, resolveModules, isModuleEnabled, term } from '../lib/verticals';
import { cacheClear as libCacheClear } from '../lib/cache';
import { setAppTZ } from '../lib/utils';
import { goHref } from '../lib/nav';
import { ensureLocalFirstFor } from '../lib/offline/mode';
import { loadShopTextStyle, caseRow, NAME_FIELDS } from '../lib/shopTextStyle';
import { syncReadScope } from '../lib/readStore';
import { readShell, saveShell, dropShell } from '../lib/shellCache';
import { mayHaveCommitted, withStatus } from '../lib/serverReach';
import { networkOnly } from '../lib/networkOnly';

// Reject a pending request after `ms` so a hung network call can never
// freeze the app on the loading screen.
const withTimeout = (promise, ms = 15000, label = 'request') =>
  Promise.race([
    promise,
    new Promise((_, reject) =>
      setTimeout(() => reject(new Error(`${label} timed out`)), ms)
    ),
  ]);

const applyTZFromProfile = (profile) => {
  // No profile (none loaded for this shop): the defaults, not the last shop's.
  if (!profile) { setAppTZ({}); return; }
  setAppTZ({
    timezone: profile.timezone,
    locale: profile.locale,
    country: profile.country,
  });
};

export const TenantContext = createContext();

export const useTenant = () => useContext(TenantContext);

export const TenantProvider = ({ children }) => {
  const { currentUser } = useAuth();
  const [currentTenant, setCurrentTenant] = useState(null);
  const [businessProfile, setBusinessProfile] = useState(null);
  const [loading, setLoading] = useState(true);
  // The shop could not be READ and this device holds no copy of it. Not "no
  // shop": App.jsx shows "Couldn't reach the server" (no answer) or "Couldn't
  // check your shop" (a refusal) instead of the setup page or an empty
  // workspace. Try again bumps tenantRetry, which re-runs initTenant in place.
  const [tenantReadFailure, setTenantReadFailure] = useState(null);
  const [tenantRetry, setTenantRetry] = useState(0);
  const [isMaintenance, setIsMaintenance] = useState(false);
  // Track which user ID we last completed a load for.
  // isSyncComplete is false until resolvedForUserId === currentUser?.id
  // This prevents GuestRoute from seeing loading=false before the first
  // initTenant has had a chance to run for the new user.
  const [resolvedForUserId, setResolvedForUserId] = useState(undefined);
  // Keep a ref to the latest currentUser so initTenant can read it
  // without being listed as an effect dependency (avoids re-trigger on
  // same-user object reference changes e.g. after TOKEN_REFRESHED).
  const currentUserRef = useRef(currentUser);
  useEffect(() => { currentUserRef.current = currentUser; }, [currentUser]);

  const currentTenantId = currentTenant?.id || null;

  // The shared read store answers only for this user and this shop. Set during
  // render (idempotent): the screens below read before this component's
  // effects would run. A different user or shop drops every held list at once.
  syncReadScope(currentUser?.id ?? null, currentTenantId);

  // Resolve "does this install bill from the local database" as soon as the
  // tenant is known, and again whenever it changes. The offline gates read a
  // cached boolean rather than recomputing per call, because they sit in
  // render paths and on every write -- so something has to tell them, and the
  // moment the tenant is known is that something.
  //
  // Set during render (idempotent, recomputed only when the tenant changes),
  // like syncReadScope above: an effect here ran AFTER the children's effects
  // on the commit the tenant resolved, so the sync engine and the sales list
  // below still saw the "no tenant" answer (mode.js ensureLocalFirstFor).
  const localFirstOn = ensureLocalFirstFor(currentTenantId);
  useEffect(() => {
    if (localFirstOn) console.info('[offline] local-first billing is ON for this tenant');
  }, [currentTenantId, localFirstOn]);

  // The shop's Text style (Proper Case by default) for name-like fields.
  // loadShopTextStyle logs its own read failure and never throws a refusal.
  useEffect(() => {
    loadShopTextStyle(currentTenantId).catch((e) => console.error('[textStyle] load threw:', e));
  }, [currentTenantId]);

  // Depend only on user ID — not the full object — so that TOKEN_REFRESHED
  // (which creates a new currentUser reference with same ID) does not trigger
  // a full tenant re-load and loading screen flash.
  const currentUserId = currentUser?.id ?? null;

  useEffect(() => {
    const cu = currentUserRef.current;
    const initTenant = async () => {
      setLoading(true);
      setTenantReadFailure(null);
      try {
        // 1. Priority: Impersonation — gated to verified GLOBAL_ADMIN only.
        // Without this check, anyone who set sessionStorage manually
        // (devtools, browser extension, replay attack) would have the UI
        // flip into another tenant's chrome on next page load.
        const impersonated = sessionStorage.getItem('nexus_impersonated_tenant');
        const callerIsGlobalAdmin = !!cu?.roles?.includes?.('GLOBAL_ADMIN');
        if (impersonated && !callerIsGlobalAdmin) {
          // Stale or tampered impersonation flag — clear it.
          sessionStorage.removeItem('nexus_impersonating');
          sessionStorage.removeItem('nexus_impersonated_tenant');
        }
        if (impersonated && callerIsGlobalAdmin) {
          const tenant = JSON.parse(impersonated);
          setCurrentTenant(tenant);
          const { data: profile } = await withTimeout(
            supabase.from('business_profile').select('*').eq('tenant_id', tenant.id).maybeSingle(),
            15000, 'business profile'
          );
          if (profile) { setBusinessProfile(profile); applyTZFromProfile(profile); }
          else { setBusinessProfile({ currencySymbol: '$' }); applyTZFromProfile(null); }
          return;
        }

        // 2. Load tenant by tenant_id, or fallback to membership lookup
        const resolvedTenantId = cu?.tenant_id;

        if (resolvedTenantId) {
          const isDesktop = typeof navigator !== 'undefined' && /Electron/i.test(navigator.userAgent);
          let tenant = null;
          let profile = null;
          // Web: the shop and its profile as saved on this device for THIS
          // user, so the shell renders at once. Still verified below: the
          // server's answer replaces it, and "access removed" drops it.
          const shell = !isDesktop ? readShell(cu?.id, resolvedTenantId) : null;
          if (shell?.tenant) {
            setCurrentTenant(shell.tenant);
            if (shell.profile) { setBusinessProfile(shell.profile); applyTZFromProfile(shell.profile); }
            setResolvedForUserId(cu?.id ?? null);
            setLoading(false);
          }
          try {
            const res = await withTimeout(Promise.all([
              supabase.from('tenants').select('*').eq('id', resolvedTenantId).maybeSingle(),
              supabase.from('business_profile').select('*').eq('tenant_id', resolvedTenantId).maybeSingle(),
            ]), 15000, 'tenant load');
            tenant  = res[0]?.data || null;
            profile = res[1]?.data || null;
            if (res[0]?.error) throw res[0].error;
            if (!isDesktop) {
              if (tenant) saveShell(cu?.id, resolvedTenantId, { tenant, profile });
              else {
                // The server answered and this user can no longer see the shop:
                // access removed. Drop the saved shell and leave the shop.
                dropShell(cu?.id);
                if (shell?.tenant) { setCurrentTenant(null); setBusinessProfile(null); applyTZFromProfile(null); }
              }
            }
            if (isDesktop) {
              try {
                const { setMeta } = await import('../lib/offline/cache.js');
                if (tenant)  await setMeta(`cachedTenant:${resolvedTenantId}`, tenant);
                if (profile) await setMeta(`cachedBusinessProfile:${resolvedTenantId}`, profile);
              } catch (_) {/* ignore cache write fail */}
            }
          } catch (netErr) {
            console.error('[tenant] shop could not be read:', netErr);
            // Nothing to show this shop from: say the server did not answer.
            // (The web keeps going on its saved shell; desktop on its copy.)
            if (!isDesktop && !shell?.tenant) setTenantReadFailure(netErr);
            if (isDesktop) {
              try {
                const { getMeta } = await import('../lib/offline/cache.js');
                tenant  = await getMeta(`cachedTenant:${resolvedTenantId}`);
                profile = await getMeta(`cachedBusinessProfile:${resolvedTenantId}`);
                if (tenant) console.info('[tenant] offline → using cached tenant');
              } catch (_) {/* ignore cache read fail */}
            }
          }
          if (tenant) setCurrentTenant(tenant);
          if (profile) { setBusinessProfile(profile); applyTZFromProfile(profile); }
        } else {
          // tenant_id missing from profile — use tenant_member_read RLS policy
          const { data: tenants, error: lookupErr } = await withTimeout(
            supabase.from('tenants').select('*').limit(1), 15000, 'tenant lookup'
          );
          // Could not look: not "this user has no shop". Without this a stall
          // (or a refusal) here landed on the shop-setup page.
          if (lookupErr && !tenants?.length) {
            console.error('[tenant] shop lookup could not be read:', lookupErr);
            setTenantReadFailure(lookupErr);
            return;
          }
          const tenant = tenants?.[0] || null;
          if (tenant) {
            setCurrentTenant(tenant);
            const { data: profile } = await withTimeout(
              supabase.from('business_profile').select('*').eq('tenant_id', tenant.id).maybeSingle(),
              15000, 'business profile'
            );
            if (profile) { setBusinessProfile(profile); applyTZFromProfile(profile); }
            else { setBusinessProfile({ currencySymbol: '$' }); applyTZFromProfile(null); }
          }
        }
      } catch (err) {
        // Network/transient failure — log and proceed so the app never
        // hangs on the loading screen.
        console.error('[tenant] initTenant failed:', err);
        setTenantReadFailure((prev) => prev || err);
      } finally {
        setResolvedForUserId(cu?.id ?? null);
        setLoading(false);
      }
    };

    if (cu) {
      initTenant();
    } else {
      setCurrentTenant(null);
      setResolvedForUserId(null);
      setLoading(false);
    }
  // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [currentUserId, tenantRetry]);

  // Re-read the open shop's row (plan, status, paid-until) after something
  // server-side changed it, e.g. a confirmed plan payment.
  // `fresh`: from the server or not at all, never the service worker's copy.
  const reloadTenant = async ({ fresh = false } = {}) => {
    if (!currentTenantId) return null;
    const read = supabase.from('tenants').select('*').eq('id', currentTenantId);
    const { data: tenant, error } = await (fresh ? networkOnly(read) : read).maybeSingle();
    if (error) throw error;
    if (tenant) setCurrentTenant(tenant);
    return tenant;
  };

  const resolveTenantBySlug = async (slug) => {
    if (!slug) return null;
    const { data: tenant } = await supabase
      .from('tenants')
      .select('*')
      .eq('slug', slug)
      .maybeSingle();
    if (tenant) {
      setCurrentTenant(tenant);
      const { data: profile } = await supabase.from('business_profile').select('*').eq('tenant_id', tenant.id).maybeSingle();
      if (profile) { setBusinessProfile(profile); applyTZFromProfile(profile); }
      else { setBusinessProfile({ currencySymbol: '$' }); applyTZFromProfile(null); }
      return tenant;
    }
    return null;
  };

  const impersonateTenant = (tenant) => {
    // Hard gate. Even with the RLS helpers now reading roles strictly
    // from public.users (so a non-admin can't actually exfiltrate data
    // via JWT spoofing), we still refuse to flip the UI into another
    // tenant's chrome unless the caller is a verified GLOBAL_ADMIN.
    // Without this, anyone who set sessionStorage in devtools would
    // see another workspace's branding + URL even though the queries
    // returned zero rows — confusing and noisy in audit logs.
    if (!currentUser?.roles?.includes('GLOBAL_ADMIN')) {
      // eslint-disable-next-line no-console
      console.warn('[security] impersonateTenant blocked — caller is not GLOBAL_ADMIN');
      return;
    }
    setCurrentTenant(tenant);
    sessionStorage.setItem('nexus_impersonating', 'true');
    sessionStorage.setItem('nexus_impersonated_tenant', JSON.stringify(tenant));
    goHref('/dashboard');
  };

  const stopImpersonating = () => {
    sessionStorage.removeItem('nexus_impersonating');
    sessionStorage.removeItem('nexus_impersonated_tenant');
    goHref('/nexus-hq');
  };

    // Trial state, exposed so the shell can warn before access changes rather
  // than letting a shop discover it mid-sale.
  const trial = currentTenant ? trialNotice(currentTenant) : null;
  const planInEffect = currentTenant ? effectivePlan(currentTenant) : null;

  // Payroll moved to Pro. A Growth shop that used it before the cut-over keeps
  // it to the end of its paid period; only the server can see its rows, so ask
  // it, and only for the shops that could qualify. null = not known yet.
  const [payrollKept, setPayrollKept] = useState(null);
  // A change of kind or switch sent without an answer: { id, of, error, holds }.
  // Kept here, not on the screen, so leaving the screen does not forget it.
  const kindSent = useRef(null);
  const [shopKindUnsure, setShopKindUnsure] = useState(null);
  const [shopKindTouched, setShopKindTouched] = useState(null);   // the shop whose kind or switch was changed here
  const askPayroll = currentTenant ? mayKeepPayroll(currentTenant) : false;
  useEffect(() => {
    setPayrollKept(null);
    if (!askPayroll) return undefined;
    let live = true;
    supabase.rpc('payroll_grandfathered').then(({ data, error }) => {
      if (!live) return;
      if (error) {
        // Unknown stays unknown (treated as yes): the server still refuses the
        // writes it should. Logged, not swallowed.
        console.warn('[plan] payroll_grandfathered failed:', error.message || error);
        return;
      }
      setPayrollKept(data === true);
    }, (err) => console.warn('[plan] payroll_grandfathered threw:', err?.message || err));
    return () => { live = false; };
  }, [currentTenant?.id, askPayroll]);

const isModuleAllowed = (moduleKey) => {
    if (currentUser?.roles?.includes('GLOBAL_ADMIN')) return true;
    if (!currentTenant) return true;
    // The EFFECTIVE plan, not the stored one: a running trial grants more than
    // the row says, and a lapsed one grants less. See tenancy.effectivePlan.
    // Payroll also follows the Growth grandfather rule (tenancy.mayKeepPayroll).
    return tenantHasModule(currentTenant, moduleKey, { payrollKept });
  };

  // ── Vertical layer (Stage A) ──────────────────────────────────────────────
  // Separate axis from plan gating above: business_type selects the default
  // module set + terminology; tenant.modules overrides. A feature shows only if
  // it is on for the vertical AND allowed by the plan.
  const businessType = normalizeType(currentTenant?.business_type);
  const tenantModules = resolveModules(currentTenant);
  const isModuleOn = (key) => isModuleEnabled(tenantModules, key);
  const t = (key) => term(businessType, key);

  const updateBusinessProfile = async (data) => {
    if (!currentTenantId) return { success: false, error: new Error('No tenant') };
    try {
      // Ensure id is always present — required NOT NULL column.
      // Reuse existing row id if known, otherwise generate a stable UUID.
      const id = businessProfile?.id || crypto.randomUUID();
      // Use upsert so it works even if no row exists yet (e.g. fresh tenant setup)
      const { data: rows, error } = withStatus(await supabase
        .from('business_profile')
        .upsert({ ...data, id, tenant_id: currentTenantId }, { onConflict: 'tenant_id' })
        .select());
      if (error) return { success: false, error };
      const saved = rows?.[0] || data;
      setBusinessProfile(prev => {
        const next = { ...prev, ...saved };
        applyTZFromProfile(next);
        return next;
      });
      return { success: true, data: saved };
    } catch (err) {
      console.error('updateBusinessProfile threw:', err);
      return { success: false, error: err };
    }
  };

  // The shop address parts and state (20261206), through set_shop_address,
  // which refuses in words and derives the printed line on the server.
  const saveShopAddress = async (rawParts, { state, stateCode } = {}) => {
    // Street, area, landmark and city in the shop's Text style; PIN as typed.
    const parts = caseRow(rawParts, NAME_FIELDS.address_parts);
    if (!currentTenantId) return { success: false, error: new Error('No shop is open.') };
    // set_shop_address writes the caller's OWN shop (current_tenant_id()).
    // A global admin viewing another shop would write their own, so refuse.
    if (sessionStorage.getItem('nexus_impersonating') === 'true') {
      return { success: false, error: new Error('The address cannot be changed while viewing another shop. Sign in as its owner.') };
    }
    try {
      const { data, error } = withStatus(await supabase.rpc('set_shop_address', {
        p_line1: parts.line1, p_area: parts.area, p_landmark: parts.landmark,
        p_city: parts.city, p_pin: parts.pin, p_state: state || '', p_state_code: stateCode || null,
      }));
      if (error) return { success: false, error };
      if (data) setBusinessProfile((prev) => ({ ...prev, ...data }));
      return { success: true, data };
    } catch (err) {
      console.error('saveShopAddress threw:', err);
      return { success: false, error: err };
    }
  };

  // Read the profile row again (after a save that could not be confirmed).
  const reloadBusinessProfile = async () => {
    if (!currentTenantId) return null;
    const { data, error } = await supabase.from('business_profile').select('*').eq('tenant_id', currentTenantId).maybeSingle();
    if (error) throw error;
    if (data) setBusinessProfile(data);
    return data;
  };

  // The kind of business and its switches (20270312). Only the server writes
  // them, for the caller's OWN shop, and its answer is what the screen shows:
  // an owner may not write the tenants row, so a direct update touched no row
  // and still said "Saved".
  // `sent` ({ of, holds }) on a call that writes: without an answer the change
  // may be there, and that is kept until the shop has been read again.
  const askShopKind = async (fn, args, patchOf, sent = null) => {
    if (!currentTenantId) return { error: new Error('No shop is open.') };
    if (sessionStorage.getItem('nexus_impersonating') === 'true') {
      return { error: new Error('This cannot be changed while viewing another shop. Sign in as its owner.') };
    }
    const failed = (error) => {
      if (error?.code === 'PGRST202') return { error: new Error('This is not available yet. Nothing was changed.') };
      const unsure = !!sent && mayHaveCommitted(error);
      if (unsure) {
        kindSent.current = { ...sent, id: currentTenantId, error };
        setShopKindUnsure(kindSent.current);
      }
      return { error, unsure };
    };
    try {
      const { data, error } = withStatus(await supabase.rpc(fn, args));
      if (error) return failed(error);
      if (!data) return failed(Object.assign(new Error('The server gave no answer.'), { status: 502 }));
      const patch = patchOf(data);
      if (patch) setCurrentTenant((prev) => (prev?.id === currentTenantId ? { ...prev, ...patch } : prev));
      if (sent) {
        kindSent.current = null;
        setShopKindUnsure(null);
        setShopKindTouched(currentTenantId);
      }
      return { data };
    } catch (err) {
      console.error(`${fn} threw:`, err);
      return failed(err);
    }
  };
  /** Without `apply`: what would show, hide and stay. Nothing is written. */
  const changeBusinessType = (type, sells = null, apply = false) =>
    askShopKind('change_business_type', { p_type: type, p_sells: sells, p_apply: apply },
      (d) => (d.applied ? { business_type: d.type, sells: d.sells, modules: d.modules } : null),
      apply ? { of: 'kind', holds: (t) => t.business_type === type && (t.sells ?? null) === (sells ?? null) } : null);
  const setShopSwitch = (key, on) =>
    askShopKind('set_shop_switch', { p_key: key, p_on: on }, (d) => ({ modules: d.modules }),
      { of: 'switch', holds: (t) => t.modules?.[key] === on });
  /** Reads the shop again after a change without an answer: true when the server holds it. */
  const confirmShopKind = async () => {
    const tenant = await reloadTenant({ fresh: true });
    if (!tenant) throw new Error('The shop could not be read.');
    const held = kindSent.current?.id === tenant.id && kindSent.current.holds(tenant);
    kindSent.current = null;
    setShopKindUnsure(null);
    if (held) setShopKindTouched(tenant.id);
    return held;
  };

  // isSyncComplete is true only when:
  // - no user (login screen) OR
  // - tenant load has completed for the current user
  // This prevents GuestRoute from redirecting to /no-access during the
  // render cycle between setCurrentUser() and the initTenant() effect.
  const isSyncComplete = !loading && resolvedForUserId === currentUserId;

  const value = {
    currentTenant,
    currentTenantId,
    tenantReadFailure,
    retryTenantLoad: () => setTenantRetry((n) => n + 1),
    businessProfile,
    loading,
    resolveTenantBySlug,
    reloadTenant,
    impersonateTenant,
    stopImpersonating,
    isModuleAllowed,
    trial,
    planInEffect,
    businessType,
    tenantModules,
    isModuleOn,
    t,
    updateBusinessProfile,
    saveShopAddress,
    reloadBusinessProfile,
    changeBusinessType,
    setShopSwitch,
    confirmShopKind,
    shopKindUnsure: shopKindUnsure?.id === currentTenantId ? shopKindUnsure : null,
    shopKindTouched: !!currentTenantId && shopKindTouched === currentTenantId,
    isMaintenance,
    setIsMaintenance,
    cacheClear: libCacheClear,
    isSyncComplete,
    // Only treat the flag as real when the caller is a verified
    // GLOBAL_ADMIN. Stops the impersonation banner / TenantResolver
    // slug-bypass from firing when a non-admin sets the flag manually.
    isImpersonating:
      sessionStorage.getItem('nexus_impersonating') === 'true' &&
      !!currentUser?.roles?.includes?.('GLOBAL_ADMIN'),
  };

  return <TenantContext.Provider value={value}>{children}</TenantContext.Provider>;
};
