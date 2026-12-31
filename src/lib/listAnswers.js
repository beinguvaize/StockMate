/**
 * What the server last answered for each whole list of a shop.
 *
 * A local-first shop's hooks show the device's copy first and read the server
 * behind it. Both arrive as plain arrays, so an empty copy looks exactly like
 * "the shop has none". This keeps the ids the server really gave, so the
 * Dashboard can compare them with what is on screen (useListAnswer).
 *
 * The two shared readers report here (lib/fetchAllPages, lib/fetchIdsThenRows)
 * from the first request to the last row: a list read in two steps, ids then
 * rows, has answered only when both have. It only watches: nothing it does can
 * change, delay or fail a read.
 */
const reads = new Map();        // `table|tenant` -> { out, ok, ids }; replaced, never edited
const listeners = new Set();
const NONE = Object.freeze({ out: 0, ok: null, ids: null });

export const listKey = (table, tenantId) => `${table}|${tenantId}`;
/**
 * `out`: reads asked and not finished. `ok`: how the last finished one went.
 * `ids`: a Set of what it gave; null when it failed or a newer one has started.
 */
export const listRead = (key) => reads.get(key) || NONE;
export const onListRead = (fn) => { listeners.add(fn); return () => listeners.delete(fn); };

const note = (key, change) => {
  reads.set(key, change(listRead(key)));
  for (const fn of [...listeners]) {
    try { fn(); } catch (err) { console.error('[listAnswers] listener failed:', err); }
  }
};

/** A read filtered by anything else (a period, a search) is not the whole list. */
const WHOLE = new Set(['select', 'order', 'offset', 'limit', 'tenant_id', 'deleted_at']);

/** `table|tenant` when this supabase query reads a shop's whole list, else null. */
export function wholeListKey(builder) {
  const url = builder?.url;
  if (!(url instanceof URL)) return null;
  const tenant = url.searchParams.get('tenant_id') || '';
  if (!tenant.startsWith('eq.') || [...url.searchParams.keys()].some((k) => !WHOLE.has(k))) return null;
  return listKey(url.pathname.split('/').pop(), tenant.slice(3));
}

/**
 * A whole-list read has started. Returns what to call with its rows when all of
 * it has arrived, or with null when it failed. Only the first call counts.
 */
export function listReadStarted(builder) {
  const key = wholeListKey(builder);
  return key ? listReadStartedAs(key) : () => {};
}

/** The same, for a read that knows its list. */
export function listReadStartedAs(key) {
  note(key, (r) => ({ ...r, out: r.out + 1, ids: null }));
  let over = false;
  return (rows) => {
    if (over) return;
    over = true;
    note(key, (r) => ({ out: r.out - 1, ok: !!rows, ids: rows ? new Set(rows.map((x) => x?.id)) : null }));
  };
}
