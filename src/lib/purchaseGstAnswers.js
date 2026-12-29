/**
 * What the server said it keeps of a purchase's GST, remembered on this device per shop.
 * Only a yes is kept: a server does not lose the columns. Read when the server cannot be
 * reached, so a bill entered without a connection carries its GST as any other.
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
