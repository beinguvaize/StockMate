/**
 * Read a wide, ordered list in two steps so Postgres never sorts wide rows.
 *
 * WHY. Production's database has ~2 MB of work_mem. The sales list read was
 * one PostgREST query: `sales.*` (which carries the `items` JSONB blob) with
 * each sale's lines nested in, ordered by created_at, 1000 rows a page. To
 * order it, Postgres sorts the WHOLE wide row -- blob, nested lines and all --
 * and for a shop with ~1,500 sales that sort is ~4 MB, so it spills to temp
 * files on every open of the Sales area. Measured on DEV at production size
 * with work_mem 2184kB (see the commit that added this file):
 *
 *   today's read, either page ............. 511 temp blocks, external merge
 *   without serials ....................... 495   (serials are not the cause)
 *   smaller pages, 200 at offset 1200 ..... 512   (OFFSET still sorts the rows
 *                                                  in front of the page)
 *   ids only, ordered ..................... 0     (quicksort, ~2 ms)
 *   full rows + lines, by id, no ORDER .... 0     (any batch size up to 1000)
 *
 * So: step 1 reads only the ids, in the order the screen wants (a narrow sort
 * that fits in memory), paged as before. Step 2 reads the full rows, nested
 * lines included, by `id=in.(...)` with NO order clause -- nothing to sort --
 * in batches sized to keep the URL short. The rows are put back in step 1's
 * order, so the caller gets exactly the list the single query used to return.
 *
 * A row that vanishes between the two steps (deleted on another till) is
 * simply absent, as it would be from a read started a moment later.
 */
import { fetchAllPages } from './fetchAllPages.js';
import { listReadStarted } from './listAnswers.js';

/**
 * Longest `in.(...)` list, in URL characters, per request. Proxies in front of
 * PostgREST refuse long request lines (commonly at 8 KB); this leaves room for
 * the select, the other filters and the host.
 */
export const ID_URL_BUDGET = 6000;
/** And never more than this many ids in one request, whatever their length. */
export const MAX_IDS_PER_BATCH = 250;
/** Batches in flight at once: fewer round trips of wall time, bounded load. */
export const BATCH_CONCURRENCY = 3;

/** What one id costs in the URL: encoded, plus quotes if PostgREST needs them, plus the comma. */
const urlCost = (id) => {
  const s = String(id);
  const quoted = /[,().:"\s]/.test(s) ? `"${s.replace(/"/g, '\\"')}"` : s;
  return encodeURIComponent(quoted).length + 3; // %2C
};

/** Split ids into batches that each fit the URL budget and the count cap. */
export function chunkIdsForUrl(ids, { budget = ID_URL_BUDGET, max = MAX_IDS_PER_BATCH } = {}) {
  const out = [];
  let cur = []; let used = 0;
  for (const id of ids) {
    const c = urlCost(id);
    if (cur.length && (cur.length >= max || used + c > budget)) { out.push(cur); cur = []; used = 0; }
    cur.push(id); used += c;
  }
  if (cur.length) out.push(cur);
  return out;
}

/**
 * @param {object} p
 * @param {() => object} p.listIds   thunk: a PostgREST builder selecting `id`, filtered and
 *                                   ORDERED as the list should be, without .range()
 * @param {(ids: string[]) => object} p.readRows  a builder for the full rows of those ids,
 *                                   with NO order clause
 * @param {(idRows: object[]) => Promise<Map<string, object>>} [p.held]  rows already here and proven
 *                                   current by what `listIds` read; not asked for again
 * @param {string} [p.label]
 * @param {{ limit: number, read: (n: number) => object, compare: Function }} [p.small]
 * @returns {Promise<{ data: object[], error: any, complete: boolean }>}  fetchAllPages' shape
 */
export async function fetchIdsThenRows(p) {
  // Reported as one read (lib/listAnswers): answered only when both steps are.
  let finished = null;
  const listIds = () => {
    const query = p.listIds();
    if (!finished) finished = listReadStarted(query);
    return query;
  };
  try {
    const res = await readBoth({ ...p, listIds });
    finished?.(res.error ? null : res.data);
    return res;
  } catch (err) {
    finished?.(null);
    throw err;
  }
}

async function readBoth({
  listIds, readRows, label = 'rows', concurrency = BATCH_CONCURRENCY, budget, max, ceiling,
  small = null, held = null,
}) {
  // Optional one-request path for reads that are usually small (a period on
  // the Dashboard): the full rows with NO order and a limit one past
  // `small.limit`. Fewer rows than that back means that is all of them, put
  // in order here; nothing was sorted on the server. Otherwise fall through
  // to ids-first. `small.read(n)` is that unordered builder, `small.compare`
  // the order the ids read would have given.
  if (small) {
    const res = await small.read(small.limit + 1);
    if (res?.error) return { data: [], error: res.error, complete: false };
    const got = Array.isArray(res?.data) ? res.data : [];
    if (got.length <= small.limit) return { data: got.slice().sort(small.compare), error: null, complete: true };
  }
  const idRes = await fetchAllPages(listIds, { label: `${label} (ids)`, ceiling, part: true });
  if (idRes.error) return { data: [], error: idRes.error, complete: false };
  const ids = [];
  const seen = new Set();
  for (const r of idRes.data) {
    if (r?.id != null && !seen.has(r.id)) { seen.add(r.id); ids.push(r.id); }
  }
  const byId = new Map(held ? await held(idRes.data) : []);
  const batches = chunkIdsForUrl(ids.filter((id) => !byId.has(id)), { budget, max });
  let failed = null;
  let next = 0;
  const worker = async () => {
    while (!failed && next < batches.length) {
      const batch = batches[next++];
      const res = await readRows(batch);
      if (res?.error) { failed = failed || res.error; return; }
      for (const row of (Array.isArray(res?.data) ? res.data : [])) if (row?.id != null) byId.set(row.id, row);
    }
  };
  await Promise.all(Array.from({ length: Math.min(concurrency, batches.length) }, worker));
  const data = ids.map((id) => byId.get(id)).filter(Boolean);
  // Hand back what arrived along with the error, as fetchAllPages does.
  if (failed) return { data, error: failed, complete: false };
  return { data, error: null, complete: idRes.complete };
}
