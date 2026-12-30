/**
 * Barcode fill on Add Product: asks the catalog-lookup Edge Function what a
 * barcode is, and works out what may go into the form. The phone follows the
 * same rules in the same words (features/inventory/data/catalog_lookup.dart).
 *
 * Only ever name and category, only into an empty field, and never a save.
 */
import { supabase } from './supabase';

export const LOOKUP_TIMEOUT_MS = 10000;

export const LOOKUP_WORDS = {
  looking: 'Looking up…',
  found: 'Found',
  part: 'Name found. Please pick a category.',
  none: 'No details found. Please type them.',
  fail: 'Could not look this up now. Type the details.',
  dup: 'You already have a product with this barcode',
  offline: 'No internet. Type the details.',
};

// ── has this server ever answered? ─────────────────────────────────────────
// The web may go out before the function does. A missing function answers 404,
// but a browser can hide that 404 behind a plain "failed to fetch" (the
// preflight fails first), which looks the same as a lost connection. So until
// the function has answered once on this device, nothing about lookups shows.
const LIVE_KEY = 'bl_catalog_lookup_live';
export const lookupIsLive = () => {
  try { return localStorage.getItem(LIVE_KEY) === '1'; } catch { return false; }
};
const setLive = (on) => {
  try { if (on) localStorage.setItem(LIVE_KEY, '1'); else localStorage.removeItem(LIVE_KEY); } catch { /* private mode: the words stay hidden */ }
};

/**
 * { kind: 'found', item } | { kind: 'none' | 'fail' | 'silent' }.
 * Never throws. 'silent': the function is not there, is switched off, or the
 * code is not one it looks up; the form then says nothing at all.
 * A direct fetch because supabase.functions.invoke falls back to the anon key
 * under Electron's file:// (see askClient.js).
 */
export async function lookupBarcode(barcode, { signal } = {}) {
  const ctl = new AbortController();
  const stop = () => ctl.abort();
  signal?.addEventListener('abort', stop);
  const timer = setTimeout(stop, LOOKUP_TIMEOUT_MS);
  const noAnswer = (why) => {
    if (!signal?.aborted) console.warn('[catalogLookup] no answer:', why);
    return { kind: lookupIsLive() ? 'fail' : 'silent' };
  };
  try {
    const { data: { session } = {} } = await supabase.auth.getSession();
    if (!session?.access_token) return noAnswer('not signed in');
    const res = await fetch(`${import.meta.env.VITE_SUPABASE_URL}/functions/v1/catalog-lookup`, {
      method: 'POST',
      signal: ctl.signal,
      headers: {
        'Content-Type': 'application/json',
        Authorization: `Bearer ${session.access_token}`,
        apikey: import.meta.env.VITE_SUPABASE_ANON_KEY,
      },
      body: JSON.stringify({ barcode }),
    });
    if (res.status === 404) { setLive(false); return { kind: 'silent' }; }
    if (!res.ok) return noAnswer(`HTTP ${res.status}`);
    const body = await res.json();
    if (body?.status === 'off') { setLive(false); return { kind: 'silent' }; }
    if (body?.status === 'not_eligible') return { kind: 'silent' };
    if (body?.status === 'found' && body.item?.display_name) { setLive(true); return { kind: 'found', item: body.item }; }
    if (body?.status === 'not_found') { setLive(true); return { kind: 'none' }; }
    if (body?.status === 'try_later' || body?.status === 'limit') { setLive(true); return { kind: 'fail' }; }
    return noAnswer(`not understood: ${body?.status}`);
  } catch (e) {
    return noAnswer(e?.message || e);
  } finally {
    clearTimeout(timer);
    signal?.removeEventListener('abort', stop);
  }
}

// ── the form ───────────────────────────────────────────────────────────────
const squash = (s) => String(s || '').normalize('NFC').toLowerCase().replace(/[^\p{L}\p{M}\p{N}]+/gu, ' ').trim();
const singular = (s) => squash(s).split(' ').map((w) => (w.length > 3 ? w.replace(/ies$/, 'y').replace(/([^s])s$/, '$1') : w)).join(' ');

/** The shop's own spelling of a category ("oils" for our "Oil"), or null. */
export const shopCategory = (label, own = []) =>
  (label ? own.find((c) => singular(c) === singular(label)) ?? null : null);

/** `barcode` is already on a product, however the leading 0 was written. */
export function barcodeTaken(barcode, existing) {
  const text = String(barcode || '').trim();
  if (!text || !existing?.size) return false;
  const code = lookupCodeOf(text);
  return [text, code, code?.replace(/^0/, '')].some((c) => c && existing.has(c));
}
// 12 digits and the same 13 with a 0 in front are one code, eligible or not.
const lookupCodeOf = (text) => (/^\d{12}$/.test(text) ? `0${text}` : /^0?\d{12}$/.test(text) ? text : null);

const empty = (v) => !String(v || '').trim();

/**
 * What an answer does to the form. `patch` goes into empty fields only.
 * `filled` remembers what we put in and what was there: a field is ours for
 * as long as it still holds exactly that.
 */
export function fillFrom(item, form, { categories = [], style = (s) => s } = {}) {
  const name = style(item.display_name);
  const own = shopCategory(item.category_label, categories);
  const patch = {};
  if (empty(form.name)) patch.name = name;
  if (empty(form.category) && own) patch.category = own;
  const filled = Object.fromEntries(Object.entries(patch).map(([k, value]) => [k, { value, before: '' }]));
  return {
    patch,
    filled,
    name,
    // Ours in the shop's text style too, as saving would put it.
    category: own || (item.category_label ? style(item.category_label) : null),
    kind: item.category_label || !empty(form.category) ? 'found' : 'part',
  };
}

export const stillOurs = (filled, form, key) => !!filled?.[key] && form[key] === filled[key].value;

/** Takes back what we filled and he has not touched since. */
export const undoPatch = (filled, form) =>
  Object.fromEntries(Object.keys(filled || {}).filter((k) => stillOurs(filled, form, k)).map((k) => [k, filled[k].before]));
