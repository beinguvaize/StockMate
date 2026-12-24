/**
 * The Dashboard's last server figures, saved on this device per user and shop,
 * so opening the page shows them at once (marked as saved) while the server
 * works out the current ones.
 *
 * One record in localStorage: { userId, tenantId, kpis, owed, pl }, each part
 * { key, value, at }. `key` is what the figure was asked for (the business day,
 * the period), and a part is only read back for the same key: yesterday's
 * "sales today" is never shown today. Read back only for the same user AND
 * shop; removed on sign-out with the saved shell (lib/shellCache dropShell).
 *
 * Cash balance is not here on purpose: that figure needs the internet and has
 * no saved copy (approved offline-message boards B and E).
 */
const KEY = 'sm.dashFigures';

const store = () => {
  try { return typeof localStorage !== 'undefined' ? localStorage : null; } catch { return null; }
};

const readAll = (userId, tenantId) => {
  const ls = store();
  if (!ls || !userId || !tenantId) return null;
  try {
    const v = JSON.parse(ls.getItem(KEY) || 'null');
    return v && v.userId === String(userId) && v.tenantId === String(tenantId) ? v : null;
  } catch {
    return null;
  }
};

/**
 * A time later than now is not a time the server answered: this device's clock
 * was ahead then, or is behind now. Such a copy is not shown and never wins.
 */
const CLOCK_SLACK_MS = 60_000;
export const inFuture = (at, now = Date.now()) => at > now + CLOCK_SLACK_MS;

/** { value, at } saved for this user, shop and key; null when there is none. */
export function readSavedFigure(userId, tenantId, part, key) {
  const p = readAll(userId, tenantId)?.[part];
  return p && p.value && p.key === String(key) && !inFuture(p.at) ? { value: p.value, at: p.at } : null;
}

/**
 * `at` is when the server gave the figure, never "now": without it nothing is
 * saved, and an older answer never replaces a newer one for the same key.
 */
export function saveFigure(userId, tenantId, part, key, value, at) {
  const ls = store();
  if (!ls || !userId || !tenantId || !value || !Number.isFinite(at) || inFuture(at)) return;
  try {
    const all = readAll(userId, tenantId) || { userId: String(userId), tenantId: String(tenantId) };
    if (all[part]?.key === String(key) && all[part].at > at && !inFuture(all[part].at)) return;
    ls.setItem(KEY, JSON.stringify({ ...all, [part]: { key: String(key), value, at } }));
  } catch (err) {
    console.warn('[dashboardSaved] could not save:', err?.message || err);
  }
}

/** Sign-out, or access removed. With a userId, only that user's record. */
export function dropSavedFigures(userId = null) {
  const ls = store();
  if (!ls) return;
  try {
    if (userId) {
      const v = JSON.parse(ls.getItem(KEY) || 'null');
      if (v && v.userId !== String(userId)) return;
    }
    ls.removeItem(KEY);
  } catch {
    try { ls.removeItem(KEY); } catch { /* blocked storage */ }
  }
}
