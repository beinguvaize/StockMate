/**
 * The top-bar note when a "needs internet" figure fills in again (board E):
 * "Up to date · cash balance updated" for about 3 s, then the plain dot.
 *
 * A tiny in-memory announcer, so a screen can say it without the top bar and
 * the screen knowing about each other. Nothing is stored.
 */
import { NOTE_MS } from './needsInternet.js';

const listeners = new Set();
let current = null; // { text, at }

/** Say what just filled in, e.g. "cash balance updated". */
export function announceRefill(text) {
  if (!text) return;
  current = { text, at: Date.now() };
  for (const fn of listeners) {
    try { fn(current); } catch (err) { console.error('[refillNote] listener failed:', err); }
  }
}

/** The note to show now, or null once NOTE_MS has passed. */
export function currentNote(now = Date.now()) {
  return current && now - current.at < NOTE_MS ? current : null;
}

export function onRefill(fn) {
  listeners.add(fn);
  return () => listeners.delete(fn);
}
