/**
 * Run a callback when the browser is idle, in every browser.
 *
 * `requestIdleCallback` does not exist in Safari (macOS and iPhone) or in the
 * WebKit view a desktop shell uses on a Mac. Calling it bare threw
 * "Can't find variable: requestIdleCallback" right after sign-in, which the
 * error boundary showed as a crash screen. Where it is missing, a short timer
 * does the same job: the work is only a pre-load, so exact timing is not
 * important.
 *
 * Returns a function that cancels the pending call.
 */
export function whenIdle(callback, win = typeof window !== 'undefined' ? window : globalThis) {
  if (typeof win.requestIdleCallback === 'function') {
    const id = win.requestIdleCallback(callback);
    return () => {
      if (typeof win.cancelIdleCallback === 'function') win.cancelIdleCallback(id);
    };
  }
  const id = win.setTimeout(callback, 200);
  return () => win.clearTimeout(id);
}
