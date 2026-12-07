/**
 * The web's saved copy of what it read, on this device (IndexedDB).
 * ==========================================================================
 *
 * One record per (user, shop, list): `${userId}|${tenantId}|${key}` ->
 * { rows, watermark, lastFull, savedAt }. Plus one meta record per shop
 * (`${userId}|${tenantId}|_meta`) holding the shop's last restore as the
 * server reported it, so a restore made elsewhere drops the copy.
 *
 * Its own database, apart from the desktop's 'stockmate-offline': the desktop
 * outbox and its cache are never touched from here, and clearing this one on
 * sign-out cannot lose an unsent bill.
 *
 * Every call is defensive: a blocked or full IndexedDB means "no saved copy",
 * never an error on screen. What is shown from here is always marked as a
 * saved copy and confirmed with the server (lib/tableStore.js).
 */
import { openDB } from 'idb';

export const READ_CACHE_DB = 'stockmate-readcache';
const STORE = 'lists';

export const cacheKey = (userId, tenantId, key) => `${userId}|${tenantId}|${key}`;
export const metaKey = (userId, tenantId) => cacheKey(userId, tenantId, '_meta');

/**
 * @param {object} [opts]
 * @param {() => Promise<any>} [opts.open]  injectable for tests
 */
export function createReadCache({ open } = {}) {
  let dbp = null;
  const db = () => {
    if (!dbp) {
      dbp = (open ? open() : openDB(READ_CACHE_DB, 1, {
        upgrade(d) { if (!d.objectStoreNames.contains(STORE)) d.createObjectStore(STORE); },
      })).catch((err) => {
        console.warn('[readCache] unavailable:', err?.message || err);
        dbp = null;
        return null;
      });
    }
    return dbp;
  };

  const get = async (k) => {
    try { const d = await db(); return d ? (await d.get(STORE, k)) ?? null : null; } catch (err) {
      console.warn('[readCache] read failed:', err?.message || err);
      return null;
    }
  };
  const put = async (k, v) => {
    try { const d = await db(); if (d) await d.put(STORE, v, k); } catch (err) {
      // Full disk, quota: the screen already has the rows; next time reads the server.
      console.warn('[readCache] write failed:', err?.message || err);
    }
  };
  const del = async (k) => {
    try { const d = await db(); if (d) await d.delete(STORE, k); } catch (err) {
      console.warn('[readCache] delete failed:', err?.message || err);
    }
  };
  /** Every record whose key starts with prefix (one shop), or all of them. */
  const clear = async (prefix = '') => {
    try {
      const d = await db();
      if (!d) return;
      if (!prefix) { await d.clear(STORE); return; }
      const keys = await d.getAllKeys(STORE);
      const tx = d.transaction(STORE, 'readwrite');
      await Promise.all(keys.filter((k) => String(k).startsWith(prefix)).map((k) => tx.store.delete(k)));
      await tx.done;
    } catch (err) {
      console.error('[readCache] clear failed:', err?.message || err);
    }
  };

  return {
    getList: (userId, tenantId, key) => get(cacheKey(userId, tenantId, key)),
    putList: (userId, tenantId, key, value) => put(cacheKey(userId, tenantId, key), value),
    deleteList: (userId, tenantId, key) => del(cacheKey(userId, tenantId, key)),
    getMeta: (userId, tenantId) => get(metaKey(userId, tenantId)),
    putMeta: (userId, tenantId, value) => put(metaKey(userId, tenantId), value),
    /** One shop's saved copy (a restore of that shop). */
    clearShop: (userId, tenantId) => clear(`${userId}|${tenantId}|`),
    /** Everything (sign-out). */
    clearAll: () => clear(''),
  };
}
