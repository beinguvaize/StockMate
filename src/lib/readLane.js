/**
 * The Dashboard's figures go to the server first; whole-list reads wait.
 *
 * Opening the web app on the Dashboard used to send every request at once: the
 * page's own figures together with a full re-read of every list. On a small
 * database they all queue behind one another, so four
 * calls that take two seconds took twenty-five.
 *
 * While the Dashboard is opening:
 *   - HOLD: whole-list reads wait until the page says its figures have
 *     answered (`release`), or HOLD_MS after the first one was held;
 *   - LIMIT: after that they run MAX_BULK at a time.
 * On every other page nothing waits, and leaving the Dashboard sends whatever
 * is still waiting.
 *
 * Only reads this file positively recognises as bulk ever wait (`laneOf`).
 * A save, a sale, a one-record look-up, a read-back after a save and every
 * request it does not recognise go straight out. So do the sync engine's own
 * "changed since" checks: it sends waiting bills only between two of those
 * rounds, so making them wait would make a bill wait. Web only: the desktop app
 * never waits. The wait happens before the request's own time limit starts.
 */

/** Reads the Dashboard shows at the top. Never wait. */
const FIRST_RPC = new Set(['get_dashboard_kpis', 'get_pl_ranged', 'get_account_balances', 'get_supplier_owed']);
/** Small extras nobody is waiting for: the backup notice, till badge, banners. */
const LATER = new Set(['rpc/backup_status', 'rpc/till_exceptions_list', 'banners']);

/** At most this many bulk reads at once. */
export const MAX_BULK = 5;
/** The longest a read is held for the figures. */
export const HOLD_MS = 8000;
/** A look-up by a few ids is a read-back; more than this is a list in batches. */
const FEW_IDS = 20;

const PAGE = '1000';   // fetchAllPages page size

/**
 * 'first' | 'list' | 'later' | null.
 * null = not ours: it never waits.
 */
export function laneOf(urlStr) {
  let url;
  try { url = new URL(urlStr); } catch { return null; }
  const at = url.pathname.indexOf('/rest/v1/');
  if (at < 0) return null;
  const path = url.pathname.slice(at + '/rest/v1/'.length);
  if (path.startsWith('rpc/') && FIRST_RPC.has(path.slice(4))) return 'first';
  if (LATER.has(path)) return 'later';
  if (path.includes('/')) return null;
  const q = url.searchParams;
  if (q.has('or')) return null;                       // the page's own date windows, searches
  // The sync engine's own reads: its checks, and its one-time download.
  if (q.has('updated_at') || (q.get('order') === 'id.asc' && q.get('select') === '*')) return null;
  if (q.get('limit') === PAGE && q.has('offset')) return 'list';
  const ids = q.get('id') || '';
  if (ids.startsWith('in.(') && ids.split(',').length > FEW_IDS) return 'list';
  return null;
}

const ORDER = ['list', 'later'];

/** `table|tenant` when this read is the first page of a shop's whole list. */
export function listKeyOf(urlStr) {
  if (laneOf(urlStr) !== 'list') return null;
  const url = new URL(urlStr);
  const tenant = url.searchParams.get('tenant_id') || '';
  if (url.searchParams.get('offset') !== '0' || !tenant.startsWith('eq.')) return null;
  return `${url.pathname.split('/').pop()}|${tenant.slice(3)}`;
}

const openingPath = () => {
  if (typeof window === 'undefined' || window.electron?.isElectron) return false;
  // '/login' and '/' too: they lead here, and reads can start on the way.
  return /^\/(login|dashboard)?\/?$/.test(window.location?.pathname || '');
};

export function createReadLane({ active = openingPath, max = MAX_BULK, holdMs = HOLD_MS } = {}) {
  const queues = { list: [], later: [] };
  const listeners = new Set();
  let running = 0;
  let released = false;
  let timer = null;            // runs whenever a read is being held, and only then
  const answerers = new Set();
  const out = new Map();       // listKey -> first pages asked (held or sent) and not answered

  const waiting = () => queues.list.length + queues.later.length;
  const tell = () => { for (const fn of listeners) fn(); };
  const stopTimer = () => { if (timer) { clearTimeout(timer); timer = null; } };

  const start = (item) => {
    running += 1;
    // A synchronous throw from the sender rejects this one read only.
    new Promise((res) => { res(item.send()); }).then(item.resolve, item.reject).finally(() => {
      running -= 1;
      pump();
      tell();
    });
  };

  function pump() {
    const open = !active();                            // another page: nothing waits
    if (!open && !released) return;
    for (const lane of ORDER) {
      while (queues[lane].length && (open || running < max)) start(queues[lane].shift());
    }
    if (!waiting()) stopTimer();
  }

  /** Tell the page how the first page of a whole list was answered. */
  const watch = (listKey, p) => {
    if (!listKey) return p;
    out.set(listKey, (out.get(listKey) || 0) + 1);
    tell();
    const say = (ok) => {
      out.set(listKey, out.get(listKey) - 1);
      for (const fn of [...answerers]) fn(listKey, ok);
      tell();
    };
    return Promise.resolve(p).then((r) => { say(r?.ok !== false); return r; }, (err) => { say(false); throw err; });
  };

  return {
    /** Run `send` now, or when its turn comes. Resolves / rejects as `send` does. */
    run(lane, send, listKey = null) {
      if (!lane || lane === 'first') return send();
      if (!active()) { if (waiting()) pump(); return watch(listKey, send()); }
      return watch(listKey, new Promise((resolve, reject) => {
        queues[lane].push({ send, resolve, reject });
        // The clock starts with the first read held and is never restarted
        // while one waits, so no read is held longer than holdMs.
        if (!released && !timer) timer = setTimeout(() => { timer = null; released = true; pump(); }, holdMs);
        pump();
        tell();
      }));
    },
    /**
     * The Dashboard is opening: hold again. A hold already begun keeps its
     * clock; reads already let go and only waiting their turn are sent now
     * rather than held a second time.
     */
    arrive() {
      if (!released) return;
      for (const lane of ORDER) while (queues[lane].length) start(queues[lane].shift());
      released = false;
    },
    /** The Dashboard's figures have answered. */
    release() {
      if (released) return;
      released = true;
      stopTimer();
      pump();
    },
    /** The Dashboard closed: send everything still waiting. */
    leave() {
      this.release();
      for (const lane of ORDER) while (queues[lane].length) start(queues[lane].shift());
    },
    /** Bulk reads waiting or running: lists on screen are not confirmed yet. */
    get busy() { return waiting() + running > 0; },
    /** true while a read of this whole list is really out. */
    isOut(listKey) { return (out.get(listKey) || 0) > 0; },
    /** fn(`table|tenant`, ok) each time a whole list's first page is answered. */
    onListAnswer(fn) { answerers.add(fn); return () => answerers.delete(fn); },
    subscribe(fn) { listeners.add(fn); return () => listeners.delete(fn); },
  };
}

export const readLane = createReadLane();
