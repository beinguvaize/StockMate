import { useCallback, useEffect, useState } from 'react';
import { supabase } from '../lib/supabase';
import { todayISOInAppTZ } from '../lib/utils';
import { usePageRead } from './usePageRead';
import { writeEpoch } from '../lib/writeEpoch';

/**
 * The Dashboard's figures from the get_dashboard_kpis RPC, shared.
 *
 * The Dashboard has always read this RPC; the side menu's low-stock count and
 * the notifications now read the SAME answer, so the number beside Inventory
 * and the one on the Dashboard cannot disagree. One answer per tenant is kept
 * here, one request is in flight at a time however many screens ask, and
 * every subscriber is told when it lands.
 *
 * Behaviour the Dashboard relied on is kept exactly: the same RPC, the same
 * arguments (p_date is today's business date in the shop's timezone), and a
 * failed read keeps the last good answer rather than blanking it. The error
 * is now also kept, so a caller can tell "unknown" from "nothing".
 */
const stores = new Map();   // tenantId -> { data, error, loading, inflight, listeners }

const storeFor = (tenantId) => {
  if (!stores.has(tenantId)) {
    stores.set(tenantId, { data: null, error: null, loading: false, fetchedAt: null, forDate: null, inflight: null, askedFor: null, listeners: new Set() });
  }
  return stores.get(tenantId);
};

const snapshot = (s) => ({ data: s.data, error: s.error, loading: s.loading, fetchedAt: s.fetchedAt, forDate: s.forDate });
const notify = (s) => { s.listeners.forEach(fn => fn()); };
const EMPTY = { data: null, error: null, loading: false, fetchedAt: null, forDate: null };

export function fetchDashboardKpis(tenantId) {
  if (!tenantId) return Promise.resolve(null);
  const s = storeFor(tenantId);
  // The shop's own today. toISOString() is UTC, so before 05:30 in India it
  // asked for YESTERDAY's figures under the "today" label.
  const todayStr = todayISOInAppTZ();
  // Past midnight, a read still out for yesterday is not today's answer.
  if (s.inflight && s.askedFor === todayStr) return s.inflight;
  s.askedFor = todayStr;
  s.loading = true;
  notify(s);
  const current = () => s.askedFor === todayStr;
  const epoch = writeEpoch();
  s.inflight = Promise.resolve(supabase.rpc('get_dashboard_kpis', { p_tenant_id: tenantId, p_date: todayStr }))
    .then(({ data, error }) => {
      if (!current()) return s.data;
      if (error) {
        console.error('[kpis] get_dashboard_kpis failed:', error.message, error);
        s.error = error.message || 'Read failed';
      } else if (data) {
        s.data = data;
        s.error = null;
        s.fetchedAt = new Date();
        s.epoch = epoch;
        s.forDate = todayStr;   // the business day these figures are for
      }
      return s.data;
    })
    .catch((err) => {
      console.error('[kpis] get_dashboard_kpis threw:', err?.message || err, err);
      if (current()) s.error = err?.message || 'Read failed';
      return s.data;
    })
    .finally(() => {
      if (!current()) return;
      s.loading = false;
      s.inflight = null;
      notify(s);
    });
  return s.inflight;
}

/** Read in the last 15 s, for today, with nothing saved from this tab since. */
export function kpisJustRead(tenantId) {
  const s = tenantId ? stores.get(tenantId) : null;
  return !!s?.data && !s.error && s.forDate === todayISOInAppTZ()
    && s.epoch === writeEpoch() && Date.now() - s.fetchedAt.getTime() < 15_000;
}

/**
 * { data, error, loading, refetch }. `enabled: false` neither reads nor
 * subscribes, so a user who may not see the figures never asks for them.
 * The first subscriber for a tenant with no answer yet starts the read.
 */
export function useDashboardKpis(tenantId, { enabled = true } = {}) {
  const on = !!tenantId && enabled;
  // A bump to re-read the store; the store itself holds the answer.
  const [, setTick] = useState(0);

  useEffect(() => {
    if (!on) return undefined;
    const s = storeFor(tenantId);
    const listener = () => setTick(n => n + 1);
    s.listeners.add(listener);
    if (!s.data && !s.inflight) fetchDashboardKpis(tenantId);
    return () => { s.listeners.delete(listener); };
  }, [tenantId, on]);

  const refetch = useCallback(() => (on ? fetchDashboardKpis(tenantId) : Promise.resolve(null)), [tenantId, on]);
  const snap = on ? snapshot(storeFor(tenantId)) : EMPTY;
  // Refresh now in the web top bar, and its "Last updated" (lib/refreshNow).
  usePageRead(refetch, { loading: !!snap.loading, error: snap.error, enabled: on });
  return { ...snap, refetch };
}

/** For tests only: forget every cached answer. */
export const __resetDashboardKpis = () => stores.clear();

export default useDashboardKpis;
