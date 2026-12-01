/**
 * Changes-only reads for the web, through the phone's probe.
 * ==========================================================================
 *
 * phone_sync_probe(p_tenant_id, p_since) is the phone's one cheap question per
 * round (supabase/migrations/20261202_phone_resume_sync.sql, v2, applied on
 * production and dev). Reused here exactly as it is -- no new SQL:
 *
 *   ask:    {"w.products": {"t": "products", "s": "<iso>"}, ...}
 *   answer: {"v": 2, "now": ..., "restored_at": ...,
 *            "t": {"w.products": {"c": <rows changed since s, capped 1000>,
 *                                 "m": <newest updated_at>,
 *                                 "d": [[id, deleted_at], ...],   hard-delete tables only
 *                                 "dx": true when more than 500 deletes}}}
 *
 * The probe does NOT return rows. It says which lists moved; only those are
 * read, and only their rows with updated_at past the watermark (soft-deleted
 * rows included, so a delete arrives as a row with deleted_at). A quiet return
 * to the tab is ONE request instead of one per list.
 *
 * It covers the phone's 18 tables only (PROBE_TABLES). accounts,
 * sales_returns, supplier_payments, orders, price_lists, product_categories
 * and everything else keep their full reads.
 *
 * Several screens asking at the same moment (every hook's focus handler fires
 * on the same visibilitychange) share ONE probe call per shop: asks made in
 * the same tick are merged.
 */
import { fetchAllPages } from './fetchAllPages.js';

/** The tables the probe answers for (its v_allowed list). */
export const PROBE_TABLES = Object.freeze([
  'sales', 'clients', 'products', 'expenses', 'suppliers', 'invoices', 'business_profile',
  'purchases', 'day_book', 'client_payments', 'employees', 'inventory_locations',
  'inventory_balances', 'product_batches', 'vehicles', 'route_stops', 'purchase_returns', 'users',
]);
/** Hard-deleted tables: the probe lists their deletions as tombstones. */
export const HARD_DELETE_TABLES = Object.freeze([
  'business_profile', 'client_payments', 'day_book', 'inventory_balances',
  'product_batches', 'purchase_returns', 'route_stops', 'users',
]);
/** The probe stops counting at 1000: at or past it, read the list whole. */
export const PROBE_COUNT_CAP = 1000;

export const probeCovers = (table) => PROBE_TABLES.includes(table);

/**
 * One probe call per shop per tick, shared by every asker.
 * @param {object} deps
 * @param {(tenantId: string, since: object, client: object) => Promise<object>} [deps.call]
 *        the RPC (default: phone_sync_probe through the first asker's client)
 * @param {(fn: Function) => void} [deps.defer]  when to send (default: next macrotask)
 */
export function createProbeBatcher({ call = (t, since, client) => probeVia(client)(t, since), defer = (fn) => setTimeout(fn, 0) } = {}) {
  const pending = new Map(); // tenantId -> { since, waiters }

  const send = async (tenantId) => {
    const batch = pending.get(tenantId);
    pending.delete(tenantId);
    if (!batch) return;
    try {
      const res = await call(tenantId, batch.since, batch.client);
      for (const w of batch.waiters) w.resolve(res);
    } catch (err) {
      for (const w of batch.waiters) w.reject(err);
    }
  };

  /**
   * @param {string} tenantId
   * @param {Record<string, {t: string, s: string}>} since  keys are the asker's own
   * @returns {Promise<{ now, restored_at, t }>}  the whole answer
   */
  const ask = (tenantId, since, client = null) => new Promise((resolve, reject) => {
    let batch = pending.get(tenantId);
    if (!batch) {
      batch = { since: {}, waiters: [], client: null };
      pending.set(tenantId, batch);
      defer(() => send(tenantId));
    }
    for (const [k, v] of Object.entries(since || {})) {
      const cur = batch.since[k];
      // Two askers, one key: the older watermark covers both.
      if (!cur || Date.parse(v.s) < Date.parse(cur.s)) batch.since[k] = v;
    }
    if (!batch.client && client) batch.client = client;
    batch.waiters.push({ resolve, reject });
  });

  return { ask, get pendingCount() { return pending.size; } };
}

/** The RPC through a supabase-js client. Throws the server's error. */
export const probeVia = (client) => async (tenantId, since) => {
  if (!client?.rpc) throw new Error('No connection to ask the server for changes.');
  const { data, error } = await client.rpc('phone_sync_probe', { p_tenant_id: tenantId, p_since: since });
  if (error) throw error;
  if (!data || data.now == null || typeof data.t !== 'object') {
    throw new Error('The change check gave no answer the app understands.');
  }
  return data;
};

/** Rows of one table changed since `since` (soft-deleted ones included), paged. */
export async function readChanged({ client, tenantId, table, select = '*', since }) {
  const res = await fetchAllPages(() => client.from(table).select(select)
    .eq('tenant_id', tenantId).gt('updated_at', since)
    .order('updated_at', { ascending: true }), { label: `${table} changes` });
  if (res?.error) throw res.error;
  return res?.data || [];
}

/**
 * What one probe answer means for one list.
 *   'full'    the answer cannot be trusted to patch the list: missing (an
 *             older probe), too many deletions to list, or the count is capped
 *   'rows'    rows moved: read them (and apply `tombstones`)
 *   'none'    nothing moved (deletions, if any, are in `tombstones`)
 */
export function decide(answer, table) {
  if (!answer || typeof answer !== 'object') return { kind: 'full', why: 'no answer for this list' };
  if (HARD_DELETE_TABLES.includes(table) && answer.dx === true) return { kind: 'full', why: 'too many deletions' };
  const c = Number(answer.c) || 0;
  if (c >= PROBE_COUNT_CAP) return { kind: 'full', why: 'too many changes' };
  const tombstones = Array.isArray(answer.d) ? answer.d : [];
  return { kind: c > 0 ? 'rows' : 'none', tombstones };
}

/**
 * Ids a tombstone list removes from what is held: a row is dropped only when
 * what is held is not newer than the delete (a row deleted and written again
 * under the same id survives) -- the phone's rule.
 */
export function tombstoneIds(held, tombstones) {
  if (!tombstones?.length) return [];
  const byId = new Map((held || []).map((r) => [String(r?.id), r]));
  const out = [];
  for (const t of tombstones) {
    const [id, at] = Array.isArray(t) ? t : [];
    if (id == null) continue;
    const row = byId.get(String(id));
    if (!row) continue;
    const rowAt = Date.parse(row.updated_at);
    const delAt = Date.parse(at);
    if (!Number.isFinite(rowAt) || !Number.isFinite(delAt) || rowAt <= delAt) out.push(row.id);
  }
  return out;
}
