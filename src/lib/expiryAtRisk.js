/**
 * Stock at risk of expiry: ONE read shared by the bell (useShellNotifications)
 * and the Dashboard's expiry alert (ExpiryAlertCard).
 *
 * Both used to ask on their own: the bell sent two count-only reads, the card
 * a third read of the rows, all with the same filter. One read of the rows
 * answers all three questions, so the bell's counts and the card's are now
 * worked out from the same rows and cannot disagree.
 *
 * The definition is unchanged (it is the card's, which the bell copied):
 *   this shop's batches (tenant filtered explicitly: a global admin's RLS sees
 *   every shop), with an expiry date, stock left (qty_remaining > 0), and an
 *   expiry on or before 30 days from now. "Expired" is the part dated before
 *   today. Both dates are the shop's calendar day: the UTC
 *   one is the day before until 05:30 in India.
 *
 * Paged (fetchAllPages): the card's read was a bare select, so past 1,000
 * at-risk batches its counts stopped short of the bell's exact counts.
 */
import { supabase } from './supabase';
import { fetchAllPages } from './fetchAllPages';
import { addDays, ymdOf } from './dashboardFigures';

/** The two dates the read and the split use, from one clock reading. */
export function expiryDates(now = Date.now()) {
  const today = ymdOf(new Date(now).toISOString());
  return { today, in30: addDays(today, 30) };
}

/** The read: rows of at-risk batches, every page. */
export function readExpiryAtRisk(client, tenantId, in30) {
  return fetchAllPages(() => client.from('product_batches')
    .select('id, expiry_date, qty_remaining, unit_cost')
    .eq('tenant_id', tenantId)
    .not('expiry_date', 'is', null)
    .gt('qty_remaining', 0)
    .lte('expiry_date', in30)
    .order('id'), { label: 'product_batches (expiry)' });
}

/**
 * The figures both readers show, from the rows.
 *   expired  batches dated before today
 *   soon     the rest (on or before 30 days from now)
 *   value    Σ qty_remaining × unit_cost (the card's "of stock at risk")
 *   total    every at-risk batch
 */
export function summariseExpiry(rows, today) {
  const list = rows || [];
  const expired = list.filter((b) => b.expiry_date < today).length;
  return {
    total: list.length,
    expired,
    soon: Math.max(0, list.length - expired),
    value: list.reduce((s, b) => s + Number(b.qty_remaining) * Number(b.unit_cost || 0), 0),
  };
}

// ── The shared answer, one per shop ──────────────────────────────────────
const stores = new Map();   // tenantId -> { data, error, loading, inflight, fetchedAt, listeners }
const storeFor = (tenantId) => {
  if (!stores.has(tenantId)) {
    stores.set(tenantId, { data: null, error: null, loading: false, inflight: null, fetchedAt: null, listeners: new Set() });
  }
  return stores.get(tenantId);
};
const notify = (s) => s.listeners.forEach((fn) => fn());

/**
 * Read (or join the read already in flight). Keeps the last good answer when
 * a read fails, with the error beside it, so "unknown" is never "nothing".
 */
export function fetchExpiryAtRisk(tenantId, { client = supabase, now = Date.now() } = {}) {
  if (!tenantId) return Promise.resolve(null);
  const s = storeFor(tenantId);
  if (s.inflight) return s.inflight;
  s.loading = true;
  notify(s);
  const { today, in30 } = expiryDates(now);
  s.inflight = Promise.resolve(readExpiryAtRisk(client, tenantId, in30))
    .then((res) => {
      if (res?.error) throw res.error;
      s.data = summariseExpiry(res?.data, today);
      s.error = null;
      s.fetchedAt = new Date();
      return s.data;
    })
    .catch((err) => {
      console.error('[expiry] at-risk read failed:', err?.message || err, err);
      s.error = err?.message || 'Read failed';
      return s.data;
    })
    .finally(() => {
      s.loading = false;
      s.inflight = null;
      notify(s);
    });
  return s.inflight;
}

export const expirySnapshot = (tenantId) => {
  const s = tenantId ? stores.get(tenantId) : null;
  return s ? { data: s.data, error: s.error, loading: s.loading, fetchedAt: s.fetchedAt } : { data: null, error: null, loading: false, fetchedAt: null };
};

export function subscribeExpiry(tenantId, fn) {
  const s = storeFor(tenantId);
  s.listeners.add(fn);
  return () => s.listeners.delete(fn);
}

/** For tests: forget every shop's answer. */
export function resetExpiryStore() { stores.clear(); }
