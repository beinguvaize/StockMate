/**
 * Do not read a whole list again when nothing in it has changed.
 * ==========================================================================
 *
 * On a local-first install every screen that opened read its lists whole,
 * although the sync had just asked the same tables "what changed since?" and
 * this device already held every row. Now a whole read leaves a SEAL: which
 * rows the server gave, in its order, and the server's own time. The next
 * screen to open asks one question for all its lists (phone_sync_probe, the
 * same one the other web shops and the phone use): has anything moved since?
 *
 *   nothing moved     the sealed rows are shown from this device's copy
 *   some rows moved   only those are read, and merged in
 *   anything unsure   the whole list is read, exactly as before
 *
 * "Unsure" is deliberately wide. A seal counts only when it is:
 *   - today's: every list is still read whole once a day (a row written with
 *     an old time is the one thing no "changed since" question can see);
 *   - this user's, in this shop;
 *   - from before no restore of the shop;
 *   - untouched: a sale or edit saved on this device changes its copy before
 *     the server has it, so that breaks the seal (`noteLocalEdit`);
 *   - whole: every sealed row is still in the copy.
 * It is written only after the rows were read back from the copy, because a
 * failed local write is not reported.
 *
 * Only a screen OPENING may use it. Refresh, a save and a realtime event read
 * the whole list, as before. Nothing here sends, queues or changes a write.
 */
import { getRecords, getMeta, setMeta } from './cache.js';
import { createProbeBatcher, decide, readChanged, tombstoneIds } from '../syncProbe.js';
import { mergeRecords, sinceWatermark } from '../recordMerge.js';
import { PAGE_SIZE } from '../fetchAllPages.js';
import { listKey, listReadStartedAs } from '../listAnswers.js';
import { todayISOInAppTZ } from '../utils.js';

/**
 * Lists that may be sealed: read with select('*'), and whose deletions the
 * probe sees. invoices are not here: an edited bill can delete its invoice row
 * for good, which the probe does not report.
 */
export const SEALED_LISTS = Object.freeze([
  'products', 'inventory_locations', 'inventory_balances', 'clients', 'suppliers', 'employees', 'users',
]);

const sealKey = (table) => `seal:${table}`;
const editKey = (table) => `localEdit:${table}`;
/** A question answered this long after the read began says nothing about it. */
const MAX_GAP_MS = 60_000;
/** Added to the time the answer took: a change saved a moment before counts as during the read. */
const READ_MARGIN_MS = 10_000;

/**
 * How long ago, on this device. Two clocks, the longer of the two: the wall
 * clock can be set back, and the other one can stand still while the computer
 * sleeps. Too long only means a list is not sealed.
 */
const stopwatch = () => {
  const wall = Date.now(); const steady = performance.now();
  return () => Math.max(Date.now() - wall, performance.now() - steady);
};

/** This device changed its own copy of `table`: the next open reads it whole. */
export async function noteLocalEdit(table) {
  if (!SEALED_LISTS.includes(table)) return;
  await setMeta(editKey(table), `${Date.now()}-${Math.random().toString(36).slice(2)}`);
}

/** Every list of one screen in one question: they ask a few ms apart. */
const probe = createProbeBatcher({ defer: (fn) => setTimeout(fn, 30) });

const project = (row, cols) => {
  const out = {};
  for (const c of cols) if (c in row) out[c] = row[c];
  return out;
};

/** The sealed rows from the copy, in the server's order; null when one is missing. */
async function sealedRows(table, seal) {
  const byId = new Map((await getRecords(table)).map((r) => [r.id, r]));
  const rows = seal.ids.map((id) => byId.get(id));
  // Only the server's own columns: the copy also keeps search keys of its own.
  return rows.every(Boolean) ? rows.map((r) => project(r, seal.cols)) : null;
}

/** More rows than this to find a place for: the whole list is read instead. */
const MAX_TO_PLACE = 50;

/**
 * The server's order, kept. Only a row that is new, or whose sort key changed,
 * is moved; it goes where the fewest rows are out of order with it. The rest
 * is never sorted here: a browser does not sort names as the database does, so
 * one changed price would move rows nobody touched. (Beside a name the two sort
 * differently, a new row can sit a place off until the next whole read.)
 * null = too many to place.
 */
function inServerOrder(held, rows, upserted, compare) {
  if (!compare || !upserted.length) return rows;
  const was = new Map(held.map((r) => [r.id, r]));
  const touched = new Set(upserted);
  const toPlace = rows.filter((r) => touched.has(r.id) && !(was.has(r.id) && compare(was.get(r.id), r) === 0));
  if (toPlace.length > MAX_TO_PLACE) return null;
  const moving = new Set(toPlace.map((r) => r.id));
  const out = rows.filter((r) => !moving.has(r.id));
  for (const row of toPlace.sort(compare)) {
    let best = 0; let at = 0; let score = 0;
    out.forEach((r, i) => {
      score += compare(r, row) <= 0 ? -1 : 1;
      if (score < best) { best = score; at = i + 1; }
    });
    out.splice(at, 0, row);
  }
  return out;
}

/** The list from this device, brought up to date; null = read it whole. */
async function fromSeal({ table, tenantId, client, compare }, seal, ans) {
  if (ans.restored_at && !(Date.parse(ans.restored_at) < Date.parse(sinceWatermark(seal.at)))) return null;
  const said = decide(ans.t?.[table], table);
  if (said.kind === 'full') return null;
  const changed = said.kind === 'rows'
    ? await readChanged({ client, tenantId, table, since: sinceWatermark(seal.at) }) : [];
  // The rows are taken after the question was answered: a row deleted
  // meanwhile is missing from the copy, and then the list is read whole.
  const gone = new Set(changed.filter((r) => r.deleted_at).map((r) => r.id));
  const held = await sealedRows(table, { ...seal, ids: seal.ids.filter((id) => !gone.has(id)) });
  if (!held) return null;
  const merged = mergeRecords(held, changed, { tenantId, removeIds: tombstoneIds(held, said.tombstones) });
  const rows = inServerOrder(held, merged.rows, merged.upserted, compare);
  return rows && { rows, changed };
}

/**
 * The list a screen shows, from the server or proven unchanged by it.
 *
 * @param {object} o
 * @param {string} o.table
 * @param {() => Promise<{data, error}>} o.query  the whole read
 * @param {object|null} o.opts   the hook's options (key, tenantId, reuse, delta)
 * @param {{userId, tenantId}} o.scope  who is signed in, and where
 * @returns {Promise<{ data, error, store: object[], seal: () => Promise<void> }>}
 *   store: rows to put in the device's copy. seal: call once they are in it.
 */
export async function readList({ table, query, opts, scope }) {
  const whole = async () => {
    const res = await query();
    return { ...res, store: Array.isArray(res?.data) ? res.data : [], seal: async () => {} };
  };
  const tenantId = opts?.tenantId;
  const client = opts?.delta?.client;
  if (!opts?.reuse || opts.key !== table || !client?.rpc || !SEALED_LISTS.includes(table)
    || !scope?.userId || !tenantId || String(scope.tenantId) !== String(tenantId)) return whole();

  const who = `${scope.userId}|${tenantId}`;
  const today = todayISOInAppTZ();
  const edit = (await getMeta(editKey(table))) || null;
  const kept = await getMeta(sealKey(table));
  const seal = kept && kept.who === who && kept.day === today && kept.edit === edit ? kept : null;
  const ask = () => probe.ask(tenantId, seal ? { [table]: { t: table, s: sinceWatermark(seal.at) } } : {}, client);

  /** Seal what is now on this device, if it is all there and nobody touched it. */
  const sealer = (rows, at, day) => async () => {
    const copy = new Map((await getRecords(table)).map((r) => [r.id, r]));
    // A row given twice: two rows alike in the sort changed places between two
    // pages, so another row may have been left out though nothing changed.
    if (new Set(rows.map((r) => r.id)).size !== rows.length) return;
    const allThere = rows.every((r) => copy.has(r.id) && copy.get(r.id).updated_at === r.updated_at);
    if (!at || !allThere || ((await getMeta(editKey(table))) || null) !== edit) return;
    const cols = [...new Set(rows.flatMap((r) => Object.keys(r)))];
    await setMeta(sealKey(table), { who, day, edit, at, ids: rows.map((r) => r.id), cols });
  };

  /**
   * Pages are cut by position, so a row added, renamed or deleted while a long
   * list was being read can leave out one nobody touched, and no "changed
   * since" question would ever bring it back. Such a list is sealed only if
   * the server says nothing in it moved during the read. `at` is the server's
   * time, given at most `afterMs` after the read began.
   */
  const heldStill = async (rows, at, afterMs) => {
    if (rows.length < PAGE_SIZE) return true;
    const since = new Date(Date.parse(at) - afterMs - READ_MARGIN_MS).toISOString();
    const said = decide((await probe.ask(tenantId, { [table]: { t: table, s: since } }, client)).t?.[table], table);
    return said.kind === 'none' && !said.tombstones.length;
  };

  if (seal) {
    const finished = listReadStartedAs(listKey(table, tenantId));
    let ans = null;
    try {
      ans = await ask();
      const got = await fromSeal({ table, tenantId, client, compare: opts.delta.compare }, seal, ans);
      if (got) {
        finished(got.rows);
        return { data: got.rows, error: null, store: got.changed, seal: sealer(got.rows, ans.now, seal.day) };
      }
    } catch (err) {
      console.warn(`[listSeal] ${table}: change check failed, reading the whole list:`, err?.message || err);
    }
    // Still being read: the whole read below reports how it ends.
    const res = await whole();
    finished(res.error ? null : res.store);
    if (res.error || res.complete === false || !ans) return res;
    // Sealed again as of the question, which was answered before this read
    // began: anything that changes from then on is asked for next time.
    return { ...res, seal: async () => { if (await heldStill(res.store, ans.now, 0)) await sealer(res.store, ans.now, today)(); } };
  }

  // Read whole, and ask the server's time beside it for the seal.
  const sinceStart = stopwatch();
  const asked = ask().then((ans) => ({ at: ans.now, tookMs: sinceStart() }), () => null);
  const res = await whole();
  if (res.error || res.complete === false) return res;
  return {
    ...res,
    seal: async () => {
      const t = await asked;
      if (t?.at && t.tookMs < MAX_GAP_MS && await heldStill(res.store, t.at, t.tookMs)) await sealer(res.store, t.at, today)();
    },
  };
}
