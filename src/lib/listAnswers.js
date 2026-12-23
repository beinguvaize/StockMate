/**
 * Which whole lists the server has really answered for.
 *
 * A local-first shop's hooks show the device's copy first and read the server
 * behind it. Both arrive as plain arrays, so an empty copy looks exactly like
 * "the shop has none". Two facts tell them apart, and both come from the read
 * itself, never from guessing at requests:
 *
 *   trackList   the whole read, from asking to its last row. A list read in
 *               two steps (bill ids, then the bills) has succeeded only when
 *               every step has.
 *   fromServer  marks the array a hook puts on screen from a server answer.
 *               The device's copy is never marked.
 */
const given = new WeakSet();
const reads = new Map();        // `table|tenant` -> { out, ok }; replaced, never edited
const listeners = new Set();
const NONE = Object.freeze({ out: 0, ok: null });

export const listKey = (table, tenantId) => `${table}|${tenantId}`;
/** `out`: reads asked and not finished. `ok`: how the last finished one went. */
export const listRead = (key) => reads.get(key) || NONE;
export const onListRead = (fn) => { listeners.add(fn); return () => listeners.delete(fn); };

const note = (key, change) => {
  reads.set(key, change(listRead(key)));
  for (const fn of [...listeners]) fn();
};

/** The same query, with its start and its real outcome noted. */
export const trackList = (table, tenantId, query) => async () => {
  const key = listKey(table, tenantId);
  note(key, (r) => ({ ...r, out: r.out + 1 }));
  let ok = false;
  try {
    const res = await query();
    ok = !res?.error;
    return res;
  } finally {
    note(key, (r) => ({ out: r.out - 1, ok }));
  }
};

export const fromServer = (rows) => { given.add(rows); return rows; };
export const isFromServer = (rows) => !!rows && given.has(rows);
