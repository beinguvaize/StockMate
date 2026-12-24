// The close this tab sent and has not finished with. A close can be saved while
// its answer is lost: the closed_at kept here says the closed day is our own,
// so its cash difference is still posted. Kept in sessionStorage so a reload
// does not forget it.
import { ALL_STORES } from './dayBookView';

const name = (key) => `sm-day-close:${key}`;
const kept = new Map(); // where storage is refused

export const closeKey = (tenantId, date, locationId) => `${tenantId}|${date}|${locationId || ALL_STORES}`;

export function readSent(key) {
  try { const raw = sessionStorage.getItem(name(key)); if (raw) return JSON.parse(raw); } catch (_) { /* kept in memory */ }
  return kept.get(key) || null;
}
export function writeSent(key, sent) {
  kept.set(key, sent);
  try { sessionStorage.setItem(name(key), JSON.stringify(sent)); } catch (_) { /* kept in memory */ }
}
export function clearSent(key) {
  kept.delete(key);
  try { sessionStorage.removeItem(name(key)); } catch (_) { /* kept in memory */ }
}

export const sameClose = (a, b) => !!a && !!b && Date.parse(a) === Date.parse(b);

/** One cash difference row for one close: posting it again is a duplicate id. */
export const differenceId = (key, closedAt) => {
  const [tenantId, , locationId] = key.split('|');
  return `DCV-${tenantId}-${locationId.slice(0, 8)}-${Date.parse(closedAt)}`;
};
