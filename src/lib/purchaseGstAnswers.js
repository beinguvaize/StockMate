import { probeConnectivity } from './supabase';

/**
 * What the server said it keeps of a purchase's GST, remembered on this device per shop.
 * Only a yes is kept: a server does not lose the columns. Read when there is no network, so a bill entered without a connection carries its GST as any other.
 */
const key = (tenantId, name) => `sm:purchase-gst:${tenantId}:${name}`;

/** answer: true | false, or null for none, which changes nothing. */
export function rememberAnswer(tenantId, name, answer) {
  try {
    if (answer === true) window.localStorage.setItem(key(tenantId, name), 'yes');
    else if (answer === false) window.localStorage.removeItem(key(tenantId, name));
  } catch (e) {
    console.warn('[purchases] this device could not remember a GST setting:', e);
  }
}

/** true, or null when no yes is known. */
export function rememberedYes(tenantId, name) {
  try {
    return window.localStorage.getItem(key(tenantId, name)) === 'yes' ? true : null;
  } catch (e) {
    console.warn('[purchases] this device could not read a GST setting:', e);
    return null;
  }
}

/** The browser says there is no connection. */
export const noConnection = () => typeof navigator !== 'undefined' && navigator.onLine === false;

/** The request could not leave, in the browsers' own words. One given up after a wait is not this. */
const NOT_SENT = /failed to fetch|load failed|networkerror|network connection|internet connection/i;
const GIVEN_UP = /timed? ?out|abort/i;
export function couldNotLeave(err) {
  const text = `${err?.name || ''} ${err?.message || err || ''}`;
  return NOT_SENT.test(text) && !GIVEN_UP.test(text);
}

const TRY_MS = 4000;
let trying = null;
const tryServer = async () => {
  let answered = false;
  let failure = null;
  await probeConnectivity(TRY_MS, (url, init) => fetch(url, init).then(
    (res) => { answered = true; return res; },
    (e) => { failure = e; throw e; },
  ));
  if (answered) return false;
  return noConnection() || couldNotLeave(failure);
};

/**
 * Is there no network? One short try of the server decides, also when the browser says
 * offline, which can be wrong. A server that is only slow is there, unless the browser says
 * offline as well. Stricter than isOfflineError, which asks whether a write may have gone
 * through: here a wrong yes gives a bill the shop's old GST settings.
 */
export function noNetwork() {
  trying = trying || tryServer().catch((e) => {
    console.error('[purchases] could not check the connection:', e);
    return false;
  }).finally(() => { trying = null; });
  return trying;
}
