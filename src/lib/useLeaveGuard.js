/**
 * Ask before a page that holds half-done work is left: a menu link or any
 * navigate(), the browser's Back button, and a reload or closed tab (there the
 * browser shows its own words). The app uses BrowserRouter / HashRouter, where
 * react-router's useBlocker is not available.
 *
 * message: the question, or null when there is nothing to lose. The returned
 * function asks it for a button of the page itself: true = go on.
 */
import { useCallback, useContext, useEffect, useRef } from 'react';
import { UNSAFE_NavigationContext as NavigationContext } from 'react-router-dom';
import { markUnsaved } from './unsavedWork';

// Back and Forward: popstate listeners on window run in the order they were
// added, and only an earlier one can keep it from the router. So this one is
// added when the module loads; App.jsx imports it before the router starts.
let onBack = null;
if (typeof window !== 'undefined') window.addEventListener?.('popstate', (e) => onBack?.(e));

/** Every push and replace asks first. Returns the way back. */
function askFirst(navigator, mayLeave) {
  const real = { push: navigator.push, replace: navigator.replace };
  for (const how of ['push', 'replace']) {
    navigator[how] = (...args) => { if (mayLeave()) real[how].apply(navigator, args); };
  }
  return () => Object.assign(navigator, real);
}

export function useLeaveGuard(message, key) {
  const navigator = useContext(NavigationContext)?.navigator;   // none: drawn outside a router
  const text = useRef(message);
  useEffect(() => { text.current = message; }, [message]);
  const active = !!message;
  const mayLeave = useCallback(() => !text.current || window.confirm(text.current), []);

  useEffect(() => {
    if (!active) return undefined;
    markUnsaved(key, true);   // an app update waits, or asks

    const release = navigator ? askFirst(navigator, mayLeave) : () => {};

    // The address has already moved when popstate comes. To stay, the router
    // must not hear of it and the address goes back.
    const here = window.history?.state?.idx;
    let returning = false;
    onBack = (e) => {
      if (returning) {
        returning = false;
        if (e.state?.idx === here) { e.stopImmediatePropagation(); return; }
      }
      if (mayLeave()) return;
      e.stopImmediatePropagation();
      // An entry the router did not make has no number: an address typed after
      // the #, or an anchor. Such an entry is a new one, so back is one step.
      // This page itself opened by such an address: where it lies is not known,
      // so no step is taken. The page stays; only the address is the other one.
      const diff = here - e.state?.idx;
      const steps = here === undefined || here === null ? 0 : Number.isNaN(diff) ? -1 : diff;
      if (steps) { returning = true; window.history.go(steps); }
    };
    const onUnload = (e) => { e.preventDefault(); e.returnValue = ''; };
    window.addEventListener('beforeunload', onUnload);
    return () => {
      markUnsaved(key, false);
      release();
      onBack = null;
      window.removeEventListener('beforeunload', onUnload);
    };
  }, [active, navigator, key, mayLeave]);

  return mayLeave;
}
