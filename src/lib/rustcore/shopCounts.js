/**
 * The real shops' check, sent to the server: whole numbers per day, nothing else.
 * ==========================================================================
 *
 * shadow.js counts here when the check runs in a real shop (flag.js
 * SHOP_CHECK_ON, off). Each shop's counts are kept in this browser per day;
 * once a day is over its totals go to record_rust_check (migration 20270252),
 * at most one round a day, when the browser is idle and online. Not through
 * the sale queue: losing a count costs nothing.
 *
 * Never counted twice: a day has one random id, made with its first count, and
 * what is sent is the day's TOTAL. The server keeps the larger figure, so a
 * send whose answer was lost is simply sent again. The id dies with the day.
 *
 * Kept: { [shop id]: { tried, days: { 'YYYY-MM-DD': { key, bills, edited } } } }
 */
import { browserStorage } from './flag';
import { todayISOInAppTZ } from '../utils';
import { quietImport } from './quietLoad';

export const DAYS_KEY = 'bl.rustCheck.days';
/** Days not sent yet that are kept; older ones are dropped. */
export const KEEP_DAYS = 14;

const FIELDS = ['same', 'known_diff', 'unknown_diff', 'skipped', 'failed'];
const none = () => Object.fromEntries(FIELDS.map((f) => [f, 0]));

function read(storage) {
  try {
    const v = JSON.parse(storage?.getItem(DAYS_KEY) || '{}');
    return v && typeof v === 'object' && !Array.isArray(v) ? v : {};
  } catch {
    return {};
  }
}

/** Which number an outcome adds to (null: not counted). */
export function fieldOf(status, known) {
  if (status === 'same' || status === 'skipped') return status;
  if (status === 'different') return known ? 'known_diff' : 'unknown_diff';
  return status === 'core-error' || status === 'failed' ? 'failed' : null;
}

/** Adds one outcome to the shop's day. Never throws. */
export function countShopDay(tenantId, { status, known = false, edited = false }, deps = {}) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    const field = fieldOf(status, known);
    if (!storage || !tenantId || !field) return;
    const all = read(storage);
    const shop = all[tenantId] || (all[tenantId] = { tried: null, days: {} });
    const day = deps.today || todayISOInAppTZ();
    const d = shop.days[day] || (shop.days[day] = { key: (deps.newKey || (() => crypto.randomUUID()))(), bills: none(), edited: none() });
    d[edited ? 'edited' : 'bills'][field] += 1;
    for (const old of Object.keys(shop.days).sort().slice(0, -KEEP_DAYS)) delete shop.days[old];
    storage.setItem(DAYS_KEY, JSON.stringify(all));
  } catch {
    // storage blocked or full: counting is best effort
  }
}

const sendRow = async (params) => (await quietImport('supabase', () => import('../supabase'))).restRpc('record_rust_check', params);

/**
 * Sends the shop's finished days, one try a day. A day is forgotten only when
 * the server has answered for it; a failure is logged and tried the next day.
 * Never throws. Returns what it did (for tests).
 */
export async function sendShopDays(tenantId, deps = {}) {
  try {
    const storage = 'storage' in deps ? deps.storage : browserStorage();
    const today = deps.today || todayISOInAppTZ();
    const online = 'online' in deps ? deps.online : typeof navigator === 'undefined' || navigator.onLine !== false;
    const shop = read(storage)[tenantId];
    if (!shop || !online || shop.tried === today) return { sent: 0 };
    const days = Object.keys(shop.days || {}).filter((d) => d < today).sort();
    if (!days.length) return { sent: 0 };

    const change = (fn) => {
      const all = read(storage);
      if (!all[tenantId]) return;
      fn(all[tenantId]);
      storage.setItem(DAYS_KEY, JSON.stringify(all));
    };
    change((s) => { s.tried = today; }); // before the send: a second tab does not repeat it
    let sent = 0;
    for (const day of days) {
      const d = shop.days[day];
      for (const part of ['bills', 'edited']) {
        const n = d[part] || none();
        if (!FIELDS.some((f) => n[f] > 0)) continue;
        const { error } = await (deps.send || sendRow)({
          p_tenant_id: tenantId, p_day: day, p_day_key: d.key, p_edited: part === 'edited',
          ...Object.fromEntries(FIELDS.map((f) => [`p_${f}`, n[f] || 0])),
        });
        if (error) {
          console.warn('[rust-shadow] the day\'s counts were not sent; tried again tomorrow', error?.message || error);
          return { sent, failed: true };
        }
      }
      change((s) => { delete s.days[day]; });
      sent += 1;
    }
    return { sent };
  } catch (err) {
    console.warn('[rust-shadow] the day\'s counts were not sent; tried again tomorrow', err?.message || err);
    return { sent: 0, failed: true };
  }
}
