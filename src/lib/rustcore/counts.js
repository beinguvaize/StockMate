/**
 * The Rust core check's counts: every outcome, per place, in this browser.
 * Its own small file, so a page that could not load the check can count that.
 */
import { browserStorage } from './flag';

export const STATS_KEY = 'bl.rustShadow.stats';

const emptyCounts = () => ({ compared: 0, same: 0, different: 0, coreError: 0, failed: 0, skipped: {}, classes: {} });

/** { since, where: { [where]: counts } } from storage (never throws). */
export function shadowStats(storage = browserStorage(), statsKey = STATS_KEY) {
  try {
    const v = JSON.parse(storage?.getItem(statsKey) || 'null');
    if (v && typeof v === 'object' && v.where && typeof v.where === 'object') return v;
  } catch {
    // unreadable: start again
  }
  return { since: null, where: {} };
}

/** Counts one outcome. `extra` = { reason } for a skip, { cls } for a difference. */
export function countOutcome(where, status, extra = {}, storage = browserStorage(), statsKey = STATS_KEY) {
  try {
    const st = shadowStats(storage, statsKey);
    if (!st.since) st.since = new Date().toISOString();
    const c = { ...emptyCounts(), ...(st.where[where] || {}) };
    if (status === 'same' || status === 'different') c.compared += 1;
    if (status === 'same') c.same += 1;
    if (status === 'different') {
      c.different += 1;
      const k = extra.cls || 'unexplained';
      c.classes = { ...c.classes, [k]: (c.classes[k] || 0) + 1 };
    }
    if (status === 'skipped') {
      const k = extra.reason || 'unknown';
      c.skipped = { ...c.skipped, [k]: (c.skipped[k] || 0) + 1 };
    }
    if (status === 'core-error') c.coreError += 1;
    if (status === 'failed') c.failed += 1;
    st.where[where] = c;
    storage?.setItem(statsKey, JSON.stringify(st));
  } catch {
    // storage blocked or full: counting is best effort
  }
}
