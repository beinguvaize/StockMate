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
const onPageHide = () => { asked = NOTHING; send(); };

export function openCustomerScreen(url) {
  window.addEventListener('message', onMessage);
  window.addEventListener('pagehide', onPageHide);
  screen = window.open(url, 'payqr', FEATURES);
}

/** `state`: { pa, pn, am, tn, cur } as the screen's address carries them; null for nothing. */
export function tellCustomerScreen(state) {
  asked = state || NOTHING;
  send();
}
