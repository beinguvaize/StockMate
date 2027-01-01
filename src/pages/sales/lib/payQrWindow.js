/**
 * The customer screen: a second window (/embed/payqr) that follows what the
 * payment pane asks for. The till tells it each change by message; the screen
 * says "ready" when it has loaded, and is told again. Display only.
 */
const FEATURES = 'width=520,height=720,menubar=no,toolbar=no,location=no,status=no';
const NOTHING = { am: '0.00' };

let screen = null;
let asked = NOTHING;

const send = () => {
  if (screen && !screen.closed) screen.postMessage({ type: 'payqr', ...asked }, window.location.origin);
};
const onMessage = (e) => {
  if (e.origin === window.location.origin && e.source === screen && e.data?.type === 'payqr-ready') send();
};
// A reload of the till loses the window, so it must not be left showing an amount.
const onPageHide = () => { tellCustomerScreen(null); };

/** False when the browser gave no window; an earlier one stays linked. */
export function openCustomerScreen() {
  window.addEventListener('message', onMessage);
  window.addEventListener('pagehide', onPageHide);
  const opened = window.open('/embed/payqr', 'payqr', FEATURES);
  if (opened) screen = opened;
  return !!opened;
}

/** `state`: { pa, pn, am, tn, cur }; null for nothing. The address carries none of it. */
export function tellCustomerScreen(state) {
  // Nothing asked still names the shop, for a screen that has just loaded.
  asked = state || (asked.pn ? { ...NOTHING, pn: asked.pn } : NOTHING);
  send();
}
