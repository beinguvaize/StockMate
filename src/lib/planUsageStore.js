/**
 * One shared get_plan_usage answer for the app (plan-ended lock, 20270210,
 * and the plan limits, 20270207). Pure JS, no React: hooks subscribe.
 *
 * When it reads (and nothing else):
 *   - once per app load per shop (the first ensure() for that shop);
 *   - when the tab comes back to the front, at most once every 10 minutes;
 *   - always after a PLAN-03 refusal and after a payment completes (force);
 *   - when the shop row's PLAN fields change (plan, status, paid-until,
 *     trial end, plan after period), never on any other shop-row change;
 *   - the Plan page asks for a fresh count when it opens (as before the lock).
 *
 * Shop change: the previous shop's answer is dropped at once (open until the
 * new shop's answer arrives), and an answer that comes back for an older
 * shop is ignored. A thrown read is caught: loading ends, error is set, the
 * lock stays open (the server still refuses a live write).
 */
import { supabase } from './supabase';

export const FOCUS_REREAD_MS = 10 * 60 * 1000;

const EMPTY = Object.freeze({ tenantId: null, usage: null, error: null, loading: false, readAt: 0 });

let state = EMPTY;
let stamp = null;     // plan-fields stamp of the shop row last seen
let seq = 0;          // read counter: only the newest read for the shop lands
let inflight = null;  // { tenantId, promise }
const subs = new Set();

const set = (next) => { state = Object.freeze({ ...state, ...next }); subs.forEach((f) => f()); };

/** The rpc used. Tests replace it. */
let rpc = () => supabase.rpc('get_plan_usage');
let now = () => Date.now();

export function subscribe(fn) { subs.add(fn); return () => subs.delete(fn); }
export function getState() { return state; }

/** Snapshot for one shop: another shop's answer never shows. */
export function stateFor(tenantId) {
  if (!tenantId) return EMPTY;
  return state.tenantId === tenantId ? state : { ...EMPTY, tenantId, loading: true };
}

/** The plan fields of the shop row that can move the lock or the limits. */
export function planStamp(tenant) {
  if (!tenant) return '';
  return [tenant.plan, tenant.status, tenant.plan_paid_until, tenant.trial_end_date, tenant.plan_after_period].join('|');
}

function read(tenantId) {
  if (inflight && inflight.tenantId === tenantId) return inflight.promise;
  const my = ++seq;
  if (state.tenantId !== tenantId) set({ ...EMPTY, tenantId, loading: true });
  else set({ loading: true });
  const promise = (async () => {
    let data = null; let err = null;
    try {
      const r = await rpc();
      data = r?.data ?? null; err = r?.error ?? null;
    } catch (e) {
      err = e || new Error('get_plan_usage failed');
    }
    // A newer read, or another shop, took over: drop this answer.
    if (my !== seq || state.tenantId !== tenantId) return;
    if (err) {
      // Say so: a failed read is not "0 used", and it never locks.
      console.error('[planUsage] get_plan_usage failed:', err);
      set({ error: err, loading: false, readAt: now() });
    } else {
      set({ usage: data || null, error: null, loading: false, readAt: now() });
    }
  })().finally(() => { if (inflight?.promise === promise) inflight = null; });
  inflight = { tenantId, promise };
  return promise;
}

/**
 * Called when the shop or its plan fields (planStamp) change. Reads only on
 * the first sight of a shop, or when its plan fields changed.
 */
export function ensure(tenantId, planFields = '') {
  if (!tenantId) {
    if (state.tenantId) { seq++; inflight = null; stamp = null; set(EMPTY); }
    return undefined;
  }
  const s = planFields;
  if (state.tenantId !== tenantId) {
    // Shop changed: drop the old answer at once, ignore its late reply.
    seq++; inflight = null; stamp = s;
    set({ ...EMPTY, tenantId, loading: true });
    return read(tenantId);
  }
  if (stamp !== null && s !== stamp) { stamp = s; return refresh(tenantId); }
  stamp = s;
  if (!state.readAt && !inflight) return read(tenantId);
  return undefined;
}

/** Forced read (PLAN-03 refusal, payment done, the Plan page opening). */
export function refresh(tenantId = state.tenantId) {
  if (!tenantId) return Promise.resolve();
  // A forced read must not reuse an older one still on the way.
  if (inflight && inflight.tenantId === tenantId) { inflight = null; }
  return read(tenantId);
}

/** Tab back in front: re-read only if the last answer is 10 minutes old. */
export function onFocus(tenantId = state.tenantId) {
  if (!tenantId || state.tenantId !== tenantId) return undefined;
  if (inflight || now() - state.readAt < FOCUS_REREAD_MS) return undefined;
  return read(tenantId);
}

/** Tests only. */
export function __reset({ rpcFn, nowFn } = {}) {
  state = EMPTY; stamp = null; seq = 0; inflight = null; subs.clear();
  rpc = rpcFn || (() => supabase.rpc('get_plan_usage'));
  now = nowFn || (() => Date.now());
}
