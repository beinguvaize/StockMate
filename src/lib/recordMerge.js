/**
 * Merge a few changed records into a list already on screen, instead of
 * re-reading the whole table.
 *
 * Why this exists: every request costs about 265 ms of fixed overhead before
 * the database does anything, and the sales area was re-downloading sales (with
 * lines), clients, invoices and returns -- about 2 MB, several pages -- after
 * every save, every realtime event from anyone in the shop, and every return to
 * the tab. The records that actually changed are usually one or two.
 *
 * The rules, all of them tested (recordMerge.test.js):
 *
 *   - A row from another shop is REFUSED. Every read is filtered by tenant_id
 *     already; this is the second lock, because merging is additive and a
 *     wrong row would otherwise stay on screen until a full reload.
 *   - A row with deleted_at set is REMOVED (soft delete). Hard-deleted ids are
 *     passed in `removeIds`.
 *   - An OLDER copy never replaces a newer one: rows are compared on the
 *     server-stamped updated_at (trg_set_updated_at), so two reads that answer
 *     out of order cannot roll a row back.
 *   - The same row twice is a no-op (duplicate realtime events).
 *   - Rows not mentioned are left exactly as they are -- including rows queued
 *     in the offline outbox that the server has not seen yet.
 */

export const WATERMARK_OVERLAP_MS = 5 * 60_000;

const ms = (v) => {
  if (v == null) return null;
  const n = Date.parse(v);
  return Number.isFinite(n) ? n : null;
};

/**
 * @returns {{ rows: any[], changed: boolean, refused: number, removed: string[], upserted: string[] }}
 */
export function mergeRecords(prev, incoming, { tenantId, removeIds = [], compare } = {}) {
  const list = Array.isArray(prev) ? prev : [];
  const byId = new Map(list.map((r, i) => [r?.id, i]));
  const next = list.slice();
  const drop = new Set(removeIds.filter((x) => x != null));
  let refused = 0;
  let changed = false;
  const upserted = [];

  for (const row of incoming || []) {
    if (!row || row.id == null) continue;
    if (tenantId != null && String(row.tenant_id) !== String(tenantId)) {
      refused += 1;
      console.warn('[recordMerge] refused a row from another shop', row.id);
      continue;
    }
    const at = byId.get(row.id);
    const cur = at == null ? null : next[at];
    if (cur) {
      const a = ms(cur.updated_at);
      const b = ms(row.updated_at);
      if (a != null && b != null && b < a) continue;   // older copy: ignore
    }
    if (row.deleted_at) { drop.add(row.id); continue; }
    if (cur) {
      if (sameRow(cur, row)) continue;
      next[at] = row;
    } else {
      byId.set(row.id, next.length);
      next.push(row);
    }
    changed = true;
    upserted.push(row.id);
  }

  const removed = [];
  let rows = next;
  if (drop.size) {
    rows = next.filter((r) => {
      if (drop.has(r?.id)) { removed.push(r.id); return false; }
      return true;
    });
    if (removed.length) changed = true;
  }
  if (changed && compare) rows = rows.slice().sort(compare);
  return { rows: changed ? rows : list, changed, refused, removed, upserted };
}

function sameRow(a, b) {
  if (a === b) return true;
  try { return JSON.stringify(a) === JSON.stringify(b); } catch (_) { return false; }
}

/**
 * The newest server-stamped updated_at among `rows`, or `prev` if none is newer.
 * Uses ONLY the server's timestamps -- the device clock never enters it, so a
 * till whose clock is hours out still asks for the right rows.
 */
export function advanceWatermark(prev, rows) {
  let best = ms(prev);
  for (const r of rows || []) {
    const t = ms(r?.updated_at);
    if (t != null && (best == null || t > best)) best = t;
  }
  return best == null ? null : new Date(best).toISOString();
}

/** The `updated_at >` bound for an incremental read: the watermark less an overlap. */
export function sinceWatermark(watermark, overlapMs = WATERMARK_OVERLAP_MS) {
  const t = ms(watermark);
  if (t == null) return null;
  return new Date(t - overlapMs).toISOString();
}

/**
 * Collect ids per table and flush them together after `delayMs` of quiet, so a
 * burst of realtime events becomes one `in.(...)` read per table.
 */
export function createIdBatcher({
  delayMs = 400, onFlush,
  setTimer = (fn, t) => setTimeout(fn, t), clearTimer = (h) => clearTimeout(h),
} = {}) {
  let pending = new Map();
  let timer = null;
  const flush = () => {
    if (timer != null) { clearTimer(timer); timer = null; }
    if (!pending.size) return undefined;
    const batch = pending;
    pending = new Map();
    const out = {};
    for (const [table, ids] of batch) out[table] = [...ids];
    return onFlush?.(out);
  };
  return {
    add(table, id) {
      if (id == null) return;
      if (!pending.has(table)) pending.set(table, new Set());
      pending.get(table).add(id);
      if (timer != null) clearTimer(timer);
      timer = setTimer(() => { timer = null; flush(); }, delayMs);
    },
    flush,
    cancel() { if (timer != null) clearTimer(timer); timer = null; pending = new Map(); },
    get size() { let n = 0; for (const s of pending.values()) n += s.size; return n; },
  };
}

/** Ids this tab wrote and read back itself, so its own realtime echo is skipped. */
export function createRecentWrites({ ttlMs = 15_000, now = () => Date.now() } = {}) {
  const seen = new Map();
  return {
    mark(ids) { const t = now(); for (const id of [].concat(ids || [])) if (id != null) seen.set(id, t); },
    has(id) {
      const t = seen.get(id);
      if (t == null) return false;
      if (now() - t > ttlMs) { seen.delete(id); return false; }
      return true;
    },
  };
}

/** Sort helpers matching the server's ORDER BY for each list. */
export const byCreatedDesc = (a, b) => {
  const x = ms(a?.created_at); const y = ms(b?.created_at);
  if (x == null && y == null) return 0;
  if (x == null) return 1;          // NULLS LAST
  if (y == null) return -1;
  return y - x;
};
// Postgres' own default for DESC: NULLS FIRST (the invoices read asks for it).
export const byCreatedDescNullsFirst = (a, b) => {
  const x = ms(a?.created_at); const y = ms(b?.created_at);
  if (x == null && y == null) return 0;
  if (x == null) return -1;
  if (y == null) return 1;
  return y - x;
};
export const byDateDesc = (a, b) => String(b?.date ?? '').localeCompare(String(a?.date ?? ''));
export const byName = (a, b) => String(a?.name ?? '').localeCompare(String(b?.name ?? ''));

/**
 * After a hook's own save: read back just the saved row(s) and merge them into
 * its list, instead of re-reading every table the hook owns.
 *
 *   await readBackInto({ client: supabase, table: 'expenses', tenantId, ids: [id],
 *     setRows: setExpenses, prepare: (rows) => normalizeNumericRows(rows, EXPENSE_NUMERIC),
 *     compare: byDateDesc, cache, onFail: fetchFinanceData });
 *
 * An id the read does not return, or returns soft-deleted, leaves the list.
 * Never throws: if the read fails the save still stands (it was confirmed),
 * the reason is logged, and `onFail` -- the hook's full read -- runs instead,
 * so the list is never left quietly behind.
 *
 * @returns {Promise<{ ok: boolean, error?: Error }>}
 */
export async function readBackInto({
  client, table, tenantId, ids, select = '*', setRows, prepare = (rows) => rows, compare, cache, onFail,
}) {
  const want = [...new Set((ids || []).filter((x) => x != null && x !== ''))];
  if (!want.length || !tenantId) return { ok: true };
  try {
    const { data, error } = await client.from(table).select(select).eq('tenant_id', tenantId).in('id', want);
    if (error) throw error;
    const rows = data || [];
    const missing = want.filter((id) => !rows.some((r) => r?.id === id));
    setRows((prev) => {
      const res = mergeRecords(prev, prepare(rows), { tenantId, removeIds: missing, compare });
      return res.rows;
    });
    if (cache) {
      const live = rows.filter((r) => !r.deleted_at && String(r.tenant_id) === String(tenantId));
      const gone = [...missing, ...rows.filter((r) => r.deleted_at).map((r) => r.id)];
      await cache.put?.(table, live);
      if (gone.length) await cache.remove?.(table, gone);
    }
    return { ok: true };
  } catch (err) {
    console.error(`[${table}] saved, but reading it back failed; re-reading the list:`, err);
    try { await onFail?.(); } catch (e) { console.error(`[${table}] full re-read failed too:`, e); }
    return { ok: false, error: err };
  }
}
