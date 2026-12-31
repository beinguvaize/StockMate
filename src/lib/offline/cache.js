/**
 * offline/cache.js
 * Read / write helpers for the `records` and `meta` object stores.
 *
 * Key format: "<table>:<id>"
 * All functions are defensive — they catch and log any IndexedDB errors
 * and return safe empty values so the React app never crashes.
 */

import { getDb, INDEXED_STORES } from './db.js';
import { productKeys, nameTokens } from './normalise.js';
import { neverStored } from './tiers.js';
import { activeShopId } from './outbox.js';

/**
 * Rows per write transaction.
 *
 * putRecords used to open ONE transaction and await a put per row. At a few
 * hundred rows that is invisible; at 50,000 it is the slowest part of the
 * first sync and it holds the store the whole time. Batching bounds how long
 * any single transaction is open, which is what lets a bulk load be
 * interrupted and resumed rather than restarted.
 */
export const WRITE_BATCH = 2000;

/** Does this table have its own v2 store, or does it live in `records`? */
export const hasOwnStore = (table) => INDEXED_STORES.includes(table);

/**
 * The derived lookup keys for a row, by table.
 *
 * Computed on write because IndexedDB cannot compare case-insensitively at
 * read time. Only the two tables that are searched carry them.
 */
function decorate(table, row) {
  if (table === 'products') return { ...row, ...productKeys(row) };
  if (table === 'clients') return { ...row, name_tokens: nameTokens(row?.name) };
  return row;
}

/**
 * Which bills on this device have the server's own lines, and as of when.
 *
 * A bill's lines come nested in it (`sale_items`) from the screens' read; the
 * sync's changed-rows read brings the bill without them, and a payment taken
 * here rewrites part of it. So a stored bill says itself what it is: written
 * with its lines -> `_lines = { at: its updated_at, extra: columns this device
 * added }`; changed in any way since -> the mark goes. Read by `billsHeld`
 * only; no screen ever sees it (`plainRow`).
 */
function markLines(table, prev, row, merged) {
  if (table !== 'sales') return merged;
  if (Array.isArray(row.sale_items) && row.updated_at) {
    return { ...merged, _lines: { at: row.updated_at, extra: Object.keys(merged).filter((k) => k !== '_lines' && !(k in row)) } };
  }
  if (!prev?._lines) return merged;
  const same = Object.keys(row).every((k) => JSON.stringify(row[k]) === JSON.stringify(prev[k]));
  return same ? merged : { ...merged, _lines: null };
}

const plainRow = (row) => {
  if (!row || !('_lines' in row)) return row;
  const { _lines, ...rest } = row;
  return rest;
};

/**
 * Bills on this device that are exactly the server's, lines included.
 * @param {{ id: string, updated_at: string }[]} versions  what the server has now
 * @returns {Promise<Map<string, object>>}  id -> the row as the server gave it
 */
export async function billsHeld(versions) {
  const at = new Map((versions || []).map((v) => [v.id, v.updated_at]));
  const out = new Map();
  for (const row of await readRows('sales')) {
    if (!row._lines?.at || row._lines.at !== at.get(row.id)) continue;
    const copy = plainRow(row);
    for (const k of row._lines.extra) delete copy[k];
    out.set(row.id, copy);
  }
  return out;
}

// ─── row stores ──────────────────────────────────────────────────────────────

/**
 * Bulk-upsert rows for a table, into its own store when it has one.
 *
 * MERGES into the stored row: keys the incoming row carries replace the
 * stored ones (an explicit null included, so a cleared column is cleared);
 * keys it does not carry are kept. A read that selects only some columns
 * (the Day Book's short list on account_transactions, for one) used to
 * replace the whole cached row, so every other reader of that table then
 * saw rows with those columns gone.
 *
 * @param {string} table
 * @param {Array<Object>} rows — each row must have an `id` field
 */
export async function putRecords(table, rows) {
  try {
    if (!rows || rows.length === 0) return;
    // Online-only (tiers.js): never written to this computer, whoever asks.
    if (neverStored(table)) {
      console.warn(`[offline/cache] not storing ${rows.length} row(s) of online-only table "${table}"`);
      return;
    }
    const db = await getDb();
    if (!db) return;

    const own = hasOwnStore(table) && db.objectStoreNames.contains(table);

    for (let i = 0; i < rows.length; i += WRITE_BATCH) {
      const slice = rows.slice(i, i + WRITE_BATCH);
      const tx = db.transaction(own ? table : 'records', 'readwrite');
      await Promise.all(
        slice.map(async (row) => {
          const prev = await tx.store.get(own ? row.id : `${table}:${row.id}`);
          const base = own ? prev : prev?.data;
          const merged = markLines(table, base, row, base ? { ...base, ...row } : row);
          return own
            ? tx.store.put(decorate(table, merged))
            : tx.store.put({
              _key: `${table}:${row.id}`, table, id: row.id, data: merged, updated_at: merged.updated_at,
            });
        }),
      );
      await tx.done;
    }
  } catch (err) {
    console.error('[offline/cache] putRecords error:', err);
  }
}

/**
 * Return all non-deleted rows for a table.
 *
 * DUAL READ. A table promoted to its own store in v2 is read from there, but
 * an install upgrading from v1 has an empty new store and a full `records`
 * store until the next sync -- the upgrade deliberately copies nothing (see
 * db.js). So an empty own-store falls back to `records` rather than reporting
 * an empty catalogue, which at the till would look exactly like a shop with no
 * products in it.
 *
 * "Deleted" = deleted_at is non-null. Kept as a read-time filter as well as a
 * pull-time one: belt and braces on the one thing that must never be sold.
 */
export async function getRecords(table) {
  return (await readRows(table)).map(plainRow);
}

async function readRows(table) {
  try {
    const db = await getDb();
    if (!db) return [];
    if (neverStored(table)) return [];

    // The signed-in shop's rows only. The delta pull used to store every shop
    // the user can see, so an install may still hold another shop's rows
    // until pruneCache has run. A row with no tenant_id is kept: nothing says
    // whose it is. No shop known: unfiltered, as before.
    const shop = activeShopId();
    const ours = (r) => !shop || r.tenant_id == null || r.tenant_id === shop;

    if (hasOwnStore(table) && db.objectStoreNames.contains(table)) {
      const rows = await db.getAll(table);
      if (rows.length) return rows.filter((r) => r && !r.deleted_at && ours(r));
      // fall through to the v1 store
    }

    const records = await db.getAllFromIndex('records', 'by_table', table);
    return records
      .filter((r) => r.data && !r.data.deleted_at && ours(r.data))
      .map((r) => r.data);
  } catch (err) {
    console.error('[offline/cache] getRecords error:', err);
    return [];
  }
}

/**
 * Remove a single record by table + id.
 * @param {string} table
 * @param {string|number} id
 */
export async function removeRecord(table, id) {
  try {
    const db = await getDb();
    if (!db) return;
    // Both places: a row cached before the v2 upgrade still sits in `records`,
    // and a tombstone that only clears one of them leaves the row readable
    // through the dual read above.
    if (hasOwnStore(table) && db.objectStoreNames.contains(table)) {
      await db.delete(table, id);
    }
    await db.delete('records', `${table}:${id}`);
  } catch (err) {
    console.error('[offline/cache] removeRecord error:', err);
  }
}

/**
 * Wipe the `records` and `meta` stores.
 * Call on logout or tenant switch to prevent cross-tenant data leakage.
 */
export async function clearAll() {
  try {
    const db = await getDb();
    if (!db) return;
    // Every row store, not just `records`. This runs on logout and tenant
    // switch, so a store left behind is one tenant's catalogue visible to the
    // next person to sign in on that machine.
    const stores = ['records', 'meta', ...INDEXED_STORES.filter((t) => db.objectStoreNames.contains(t))];
    const tx = db.transaction(stores, 'readwrite');
    await Promise.all(stores.map((name) => tx.objectStore(name).clear()));
    await tx.done;
  } catch (err) {
    console.error('[offline/cache] clearAll error:', err);
  }
}

/**
 * Which tidy this computer has had. Bump it whenever a table becomes
 * online-only (leaves tiers.js ONLINE_ONLY_STILL_STORED): the tidy is keyed
 * per shop, so without a new number an install that already tidied for this
 * shop would never run it again and would keep the rows it holds.
 *
 *   1  v1.6.28: seven online-only tables, and other shops' rows.
 *   2  movement_log and payroll ("needs internet").
 */
export const CACHE_TIDY_VERSION = 2;

/**
 * One-time tidy of the local copy, once per shop and tidy version on this
 * computer: remove the rows of any other shop (the delta pull used to store
 * them) and every row of an online-only table (tiers.js neverStored), with
 * that table's watermark.
 *
 * The CACHE only. The outbox is never opened here: queued work of any shop
 * stays exactly as it is. Throws on failure and records nothing, so the
 * caller logs it and the next pull tries again.
 *
 * @returns {Promise<{ ran: boolean, removed: number }>}
 */
export async function pruneCache(shopId) {
  if (!shopId) return { ran: false, removed: 0 };
  const db = await getDb();
  if (!db) throw new Error('local database unavailable');
  const doneKey = 'cacheScopedTo';
  const versionKey = 'cacheTidyVersion';
  const done = await db.get('meta', doneKey);
  // An install that tidied before versions existed has cacheScopedTo and no
  // version: that was tidy 1, so it runs again for 2.
  const version = Number((await db.get('meta', versionKey))?.value) || (done ? 1 : 0);
  if (done?.value === shopId && version >= CACHE_TIDY_VERSION) return { ran: false, removed: 0 };

  const foreign = (row) => row && row.tenant_id != null && row.tenant_id !== shopId;
  const own = INDEXED_STORES.filter((t) => db.objectStoreNames.contains(t));
  const tx = db.transaction(['records', 'meta', ...own], 'readwrite');
  let removed = 0;

  let cur = await tx.objectStore('records').openCursor();
  while (cur) {
    const v = cur.value;
    if (neverStored(v?.table) || foreign(v?.data)) { await cur.delete(); removed += 1; }
    cur = await cur.continue();
  }
  for (const t of own) {
    let c = await tx.objectStore(t).openCursor();
    while (c) {
      if (foreign(c.value)) { await c.delete(); removed += 1; }
      c = await c.continue();
    }
  }
  const meta = tx.objectStore('meta');
  let m = await meta.openCursor();
  while (m) {
    const k = String(m.key);
    if (k.startsWith('lastSync:') && neverStored(k.slice('lastSync:'.length))) await m.delete();
    m = await m.continue();
  }
  await meta.put({ key: doneKey, value: shopId });
  await meta.put({ key: versionKey, value: CACHE_TIDY_VERSION });
  await tx.done;
  return { ran: true, removed };
}

// ─── meta store ──────────────────────────────────────────────────────────────

/**
 * Read a meta value.
 * @param {string} key
 * @returns {Promise<any>}
 */
export async function getMeta(key) {
  try {
    const db = await getDb();
    if (!db) return undefined;
    const entry = await db.get('meta', key);
    return entry?.value;
  } catch (err) {
    console.error('[offline/cache] getMeta error:', err);
    return undefined;
  }
}

/**
 * Write a meta value.
 * @param {string} key
 * @param {any} value
 */
export async function setMeta(key, value) {
  try {
    const db = await getDb();
    if (!db) return;
    await db.put('meta', { key, value });
  } catch (err) {
    console.error('[offline/cache] setMeta error:', err);
  }
}
