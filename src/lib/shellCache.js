/**
 * The shop and its business profile, saved on this device per user, so the
 * web shell renders at once (the desktop keeps its own copy in IndexedDB).
 *
 * One small record in localStorage: { userId, tenantId, tenant, profile, savedAt }.
 * Only ever read back for the same user AND the same shop the server just
 * named for that user (users.tenant_id), so another user's or another shop's
 * shell is never shown. Always verified with the server after it is shown;
 * dropped on sign-out and when the server says the shop is no longer theirs.
 */
import { dropSavedFigures } from './dashboardSaved.js';

const KEY = 'sm.shell';

const store = () => {
  try { return typeof localStorage !== 'undefined' ? localStorage : null; } catch { return null; }
};

export function readShell(userId, tenantId) {
  const ls = store();
  if (!ls || !userId || !tenantId) return null;
  try {
    const v = JSON.parse(ls.getItem(KEY) || 'null');
    if (!v || v.userId !== String(userId) || v.tenantId !== String(tenantId)) return null;
    if (!v.tenant || String(v.tenant.id) !== String(tenantId)) return null;
    return v;
  } catch {
    return null;
  }
}

export function saveShell(userId, tenantId, { tenant, profile }) {
  const ls = store();
  if (!ls || !userId || !tenantId || !tenant) return;
  try {
    ls.setItem(KEY, JSON.stringify({ userId: String(userId), tenantId: String(tenantId), tenant, profile: profile || null, savedAt: Date.now() }));
  } catch (err) {
    console.warn('[shellCache] could not save:', err?.message || err);
  }
}

/** Sign-out, or access removed. With a userId, only that user's record. */
export function dropShell(userId = null) {
  dropSavedFigures(userId);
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
