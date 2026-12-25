import { useCallback, useEffect, useState } from 'react';
import { supabase } from '../lib/supabase';
import { billsWithoutNumber, lookupIds, withBillNos } from '../lib/tillBills';
import { usePageRead } from './usePageRead';

/**
 * Till bills: the reads and the one write behind the "Till bills" page, its
 * menu count and the Sales banner. Server: till_exceptions_list and
 * till_exception_resolve (20270184_till_sales.sql). Nothing here writes
 * money or stock; the only write is marking a row dealt with.
 *
 * The reads go as GET (`{ get: true }`; till_exceptions_list is STABLE), so
 * the request share treats them as reads: a POSTed non-get_* RPC would count
 * as a write and make every other screen re-read after each menu check.
 *
 * ── Does this shop have a till? ─────────────────────────────────────────
 * The server keeps registered tills in _shop_devices, which no app login may
 * read, and no call lists them. So a shop "has a till" when the server holds
 * anything from one: a till exception of any status, or else a booked till
 * bill (till_sales, readable by every login of the shop). Asked only for a
 * login that may review till bills (canReviewTillBills); one GET when the
 * shop has till exceptions, two when it does not; once per shop per session.
 */
const stores = new Map();   // tenantId -> { data, error, loading, inflight, listeners }

const storeFor = (tenantId) => {
  if (!stores.has(tenantId)) {
    stores.set(tenantId, { data: null, error: null, loading: false, inflight: null, listeners: new Set() });
  }
  return stores.get(tenantId);
};
const notify = (s) => s.listeners.forEach((fn) => fn());

/** Tests only. */
export const resetTillStores = () => stores.clear();

const denied = (error) => error && (error.code === '42501' || /access denied/i.test(String(error.message || '')));

/** The menu's answer: { hasTill, openCount, refusedOpen }. */
export function fetchTillSummary(tenantId, client = supabase) {
  if (!tenantId) return Promise.resolve(null);
  const s = storeFor(tenantId);
  if (s.inflight) return s.inflight;
  s.loading = true;
  notify(s);
  s.inflight = (async () => {
    try {
      const { data, error } = await client.rpc('till_exceptions_list', { p_status: 'ALL', p_limit: 1 }, { get: true });
      if (error) {
        if (denied(error)) { s.data = { hasTill: false, openCount: 0, refusedOpen: 0 }; s.error = null; return s.data; }
        throw error;
      }
      const openCount = Number(data?.open_count) || 0;
      const refusedOpen = Number(data?.refused_open) || 0;
      let hasTill = Array.isArray(data?.items) && data.items.length > 0;
      if (!hasTill) {
        const r = await client.from('till_sales').select('sale_id').eq('tenant_id', tenantId).limit(1);
        if (r.error) throw r.error;
        hasTill = Array.isArray(r.data) && r.data.length > 0;
      }
      s.data = { hasTill, openCount, refusedOpen };
      s.error = null;
      return s.data;
    } catch (err) {
      console.error('[till] summary read failed:', err?.message || err, err);
      s.error = err?.message || 'Read failed';
      return s.data;
    } finally {
      s.loading = false;
      s.inflight = null;
      notify(s);
    }
  })();
  return s.inflight;
}

/** The page's own list read carries the same counts: keep the menu in step
 *  without another request. */
export function setTillCounts(tenantId, { openCount, refusedOpen }) {
  if (!tenantId) return;
  const s = storeFor(tenantId);
  const prev = s.data || { hasTill: false };
  s.data = { ...prev, hasTill: prev.hasTill || openCount > 0, openCount, refusedOpen };
  notify(s);
}

/**
 * { data, error, loading }. `enabled: false` neither reads nor subscribes:
 * a login that may not review till bills never asks.
 */
export function useTillSummary(tenantId, { enabled = true } = {}) {
  const on = !!tenantId && enabled;
  const [, setTick] = useState(0);
  useEffect(() => {
    if (!on) return undefined;
    const s = storeFor(tenantId);
    const listener = () => setTick((n) => n + 1);
    s.listeners.add(listener);
    if (!s.data && !s.inflight && !s.error) fetchTillSummary(tenantId);
    return () => { s.listeners.delete(listener); };
  }, [on, tenantId]);
  const refetch = useCallback(() => (on ? fetchTillSummary(tenantId) : Promise.resolve(null)), [on, tenantId]);
  const s = on ? storeFor(tenantId) : null;
  // A till shop's count joins "Refresh now"; a shop with no till adds nothing.
  usePageRead(refetch, { loading: !!s?.loading, error: s?.error || null, enabled: on && !!s?.data?.hasTill });
  if (!s) return { data: null, error: null, loading: false, refetch };
  return { data: s.data, error: s.error, loading: s.loading, refetch };
}

// ── the page ──────────────────────────────────────────────────────────────
const nameMap = (rows, key = 'id', val = 'name') => Object.fromEntries((rows || []).map((r) => [String(r[key]), r[val]]));
const byKey = (rows, key) => Object.fromEntries((rows || []).map((r) => [String(r[key]), r]));

/**
 * Names and figures the rows do not carry (mockup "Data I wished the server
 * gave"): product and customer names, the cashier, the booked total and the
 * bill time of a flagged bill, a shift's times. Plain reads the apps already
 * do; a failed one leaves its column plain, it does not fail the page.
 */
export async function readTillLookups(tenantId, items, client = supabase) {
  const ids = lookupIds(items);
  const noNumber = billsWithoutNumber(items);
  const read = async (ok, q) => {
    if (!ok) return [];
    try {
      const { data, error } = await q();
      if (error) { console.error('[till] lookup failed:', error.message || error); return []; }
      return data || [];
    } catch (err) { console.error('[till] lookup threw:', err?.message || err); return []; }
  };
  const [products, clients, sales, shifts, bills] = await Promise.all([
    read(ids.products.length, () => client.from('products').select('id,name').eq('tenant_id', tenantId).in('id', ids.products)),
    read(ids.clients.length, () => client.from('clients').select('id,name').eq('tenant_id', tenantId).in('id', ids.clients)),
    read(ids.sales.length, () => client.from('till_sales').select('sale_id,cashier_id,server_total,client_total,offline,billed_at').eq('tenant_id', tenantId).in('sale_id', ids.sales)),
    read(ids.shifts.length, () => client.from('till_shift_sessions').select('id,cashier_id,opened_at,closed_at,opening_cash,bills_on_till,bills_on_server,provisional').eq('tenant_id', tenantId).in('id', ids.shifts)),
    read(noNumber.length, () => client.from('sales').select('id,bill_no').eq('tenant_id', tenantId).in('id', noNumber)),
  ]);
  const userIds = new Set(ids.users);
  for (const r of sales) if (r.cashier_id) userIds.add(String(r.cashier_id));
  for (const r of shifts) if (r.cashier_id) userIds.add(String(r.cashier_id));
  const users = await read(userIds.size, () => client.from('users').select('id,name').eq('tenant_id', tenantId).in('id', [...userIds]));
  return {
    products: nameMap(products), clients: nameMap(clients), users: nameMap(users),
    tillSales: byKey(sales, 'sale_id'), shifts: byKey(shifts, 'id'), billNos: nameMap(bills, 'id', 'bill_no'),
  };
}

/**
 * One page read: the rows for the filter (OPEN for the three open filters,
 * RESOLVED for "Dealt with"), the counts for every pill, and the lookups.
 */
export async function readTillBills(tenantId, { done = false } = {}, client = supabase) {
  const list = await client.rpc('till_exceptions_list', { p_status: done ? 'RESOLVED' : 'OPEN', p_limit: 500 }, { get: true });
  if (list.error) throw list.error;
  const dealt = await client.from('till_bill_exceptions').select('id', { count: 'exact', head: true })
    .eq('tenant_id', tenantId).eq('status', 'RESOLVED');
  const items = Array.isArray(list.data?.items) ? list.data.items : [];
  const openCount = Number(list.data?.open_count) || 0;
  const refusedOpen = Number(list.data?.refused_open) || 0;
  const lookups = await readTillLookups(tenantId, items, client);
  return {
    items: withBillNos(items, lookups.billNos),
    counts: {
      open: openCount, refused: refusedOpen, flagged: Math.max(0, openCount - refusedOpen),
      done: dealt.error ? null : (dealt.count ?? null),
    },
    lookups,
  };
}

/**
 * Set aside (a refusal) or mark as seen (a flag): till_exception_resolve.
 * Idempotent on the server. Returns { ok, error }; never throws, never
 * hides the reason.
 */
export async function resolveTillBill(id, note = null, client = supabase) {
  try {
    const clean = typeof note === 'string' ? note.trim().slice(0, 500) : '';
    const { data, error } = await client.rpc('till_exception_resolve', { p_id: id, p_note: clean || null });
    if (error) {
      console.error('[till] resolve failed:', error.message || error, error);
      return { ok: false, error };
    }
    if (!data?.ok) return { ok: false, error: { message: 'The server did not confirm it' } };
    return { ok: true, error: null, duplicate: !!data.duplicate };
  } catch (err) {
    console.error('[till] resolve threw:', err?.message || err, err);
    return { ok: false, error: err };
  }
}

/** The page hook: { items, counts, lookups, loading, error, refetch }. */
export function useTillBillList(tenantId, { done = false, enabled = true } = {}) {
  const on = !!tenantId && enabled;
  const [state, setState] = useState({ items: [], counts: null, lookups: {}, loading: on, error: null });
  const refetch = useCallback(async () => {
    if (!on) return null;
    setState((p) => ({ ...p, loading: true }));
    try {
      const r = await readTillBills(tenantId, { done });
      setState({ ...r, loading: false, error: null });
      setTillCounts(tenantId, { openCount: r.counts.open, refusedOpen: r.counts.refused });
      return r;
    } catch (err) {
      console.error('[till] list read failed:', err?.message || err, err);
      setState((p) => ({ ...p, loading: false, error: err?.message || 'Read failed' }));
      return null;
    }
  }, [on, tenantId, done]);
  useEffect(() => { refetch(); }, [refetch]);
  usePageRead(refetch, { loading: state.loading, error: state.error, enabled: on });
  return { ...state, refetch };
}
