/**
 * Hooks for the "needs internet" state (lib/needsInternet, approved boards
 * offline-message A to E).
 *
 *   useOnline()             this computer's connection, as the app knows it
 *   useOnReconnect(fn)      run fn when the internet comes back (board E)
 *   useRefill(state, note)  true for ~2 s after a figure fills in again, and
 *                           the top-bar note said once
 */
import { useEffect, useRef, useState } from 'react';
import { useOffline } from '../context/OfflineContext';
import { REFILL_MS, NOTE_MS, unavailable } from '../lib/needsInternet';
import { announceRefill, currentNote, onRefill } from '../lib/refillNote';

const navOnline = () => (typeof navigator === 'undefined' ? true : navigator.onLine !== false);

/** Online when both the browser and the app's own probe (OfflineContext) say so. */
export function useOnline() {
  const { online } = useOffline();
  return online !== false && navOnline();
}

/**
 * Call `fn` each time the connection comes back. Watches the app's probe
 * (OfflineContext, which also sees "wifi up, internet down") and the
 * browser's own `online` event. No button, no reload: the figures re-read by
 * themselves.
 */
export function useOnReconnect(fn) {
  const online = useOnline();
  const ref = useRef(fn);
  useEffect(() => { ref.current = fn; });
  const was = useRef(online);
  useEffect(() => {
    if (online && was.current === false) ref.current?.();
    was.current = online;
  }, [online]);
  useEffect(() => {
    if (typeof window === 'undefined' || !window.addEventListener) return undefined;
    const back = () => ref.current?.();
    window.addEventListener('online', back);
    return () => window.removeEventListener('online', back);
  }, []);
}

/**
 * True for REFILL_MS after `state` turns 'ok' straight from a miss (offline,
 * failed or getting): the figure's soft highlight. Also says `note` once in
 * the top bar ("cash balance updated"). The highlight itself is CSS
 * (.ni-refill), which reduced motion switches off.
 */
export function useRefill(state, note) {
  const [seen, setSeen] = useState({ state, flash: 0 });
  // Adjusting state while rendering, React's own pattern for "react to a
  // prop change", so the highlight is on the very render the figure fills.
  if (seen.state !== state) {
    const wasMissed = unavailable(seen.state) || seen.state === 'getting';
    setSeen({ state, flash: state === 'ok' && wasMissed ? seen.flash + 1 : 0 });
  }
  useEffect(() => {
    if (!seen.flash) return undefined;
    if (note) announceRefill(note);
    const t = setTimeout(() => setSeen((v) => (v.flash ? { ...v, flash: 0 } : v)), REFILL_MS);
    return () => clearTimeout(t);
  }, [seen.flash, note]);
  return seen.flash > 0;
}

/** The top-bar note, while it lasts (lib/refillNote). */
export function useRefillNote() {
  const [note, setNote] = useState(() => currentNote());
  useEffect(() => onRefill(setNote), []);
  useEffect(() => {
    if (!note) return undefined;
    const t = setTimeout(() => setNote(currentNote()), Math.max(0, NOTE_MS - (Date.now() - note.at)) + 20);
    return () => clearTimeout(t);
  }, [note]);
  return note;
}
