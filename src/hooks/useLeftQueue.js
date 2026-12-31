import { useCallback, useEffect, useRef, useState } from 'react';

/**
 * How long the queue must be quiet before the list is read. Purchases are sent one after the other: read at each,
 * twenty of them after a morning offline would be twenty whole reads.
 */
export const QUIET_MS = 1500;
/** The same while others still wait to be sent: on a slow line each takes seconds. */
export const QUIET_MORE_MS = 6000;
/** While the list does not show what was sent: one more read after each of these, then no more. */
export const READ_AGAIN_MS = [2000, 8000, 20000];
const READ_LIMIT_MS = 15000;

/**
 * What waited in this computer's queue and has left it. The queue lets go of a row the moment the server takes it;
 * a page's own list has it only after its next read, which can be slow, fail, or be an answer from before. So the
 * page reads once the queue is quiet, and again (four reads in all) until its list has the row. Nothing is read
 * while nothing leaves the queue.
 *
 *   tell(waiting, refused)  what is in the queue now, rows with an id. refused: refused for good, or about to be
 *                           deleted. It can still be sent later, by the queue's own next try, and that counts too.
 *   add(row)                put in the queue by this page just now: it may be sent before the queue is read again
 *   left                    [{ id, row, refused, failed }] not on the list yet. failed: every read was used up
 *
 * `shown`: the ids on the page's list (a Set, or anything with has). `refetch({ onRead })`: the page's own read.
 */
export function useLeftQueue(tenantId, { shown, refetch }) {
  const [left, setLeft] = useState([]);
  const queued = useRef(new Map());
  const job = useRef({ ids: new Set(), must: false, tries: 0, turn: 0, timer: null });
  const now = useRef({ shown, refetch });
  useEffect(() => { now.current = { shown, refetch }; });
  // Another shop, or the page is left: nothing of the last one stays.
  useEffect(() => () => {
    clearTimeout(job.current.timer);
    job.current = { ids: new Set(), must: false, tries: 0, turn: 0, timer: null }; queued.current = new Map();
    setLeft([]);
  }, [tenantId]);

  const go = useCallback(async () => {
    const mine = job.current; const { turn } = mine; const asked = [...mine.ids];
    // The page may have read by itself meanwhile.
    if (mine.must || asked.some((id) => !now.current.shown.has(id))) await new Promise((done) => {
      const limit = setTimeout(done, READ_LIMIT_MS);
      const end = () => { clearTimeout(limit); setTimeout(done, 50); };   // the page draws what was read
      (async () => now.current.refetch?.({ onRead: end }))()
        .catch((err) => console.error('[queue] the list could not be read after something was sent:', err));
    });
    if (job.current !== mine) return;
    if (mine.turn === turn) mine.must = false;
    const there = asked.filter((id) => now.current.shown.has(id));
    for (const id of there) mine.ids.delete(id);
    if (there.length) setLeft((was) => was.filter((x) => !there.includes(x.id)));
    if (mine.turn !== turn || !mine.ids.size) return;   // more has left the queue meanwhile: that has its own read coming
    if (mine.tries < READ_AGAIN_MS.length) {
      mine.timer = setTimeout(go, READ_AGAIN_MS[mine.tries]);
      mine.tries += 1;
      return;
    }
    const open = [...mine.ids]; mine.ids.clear();
    setLeft((was) => was.map((x) => (open.includes(x.id) ? { ...x, failed: true } : x)));
  }, []);

  const tell = useCallback((waiting, refused = []) => {
    const next = new Map([...refused.map((row) => [row.id, { id: row.id, row, refused: true }]), ...waiting.map((row) => [row.id, { id: row.id, row, refused: false }])]);
    const before = [...queued.current.values()];
    const gone = before.filter((x) => !next.has(x.id));
    queued.current = next;
    // One refused just now is read for as well: it does not belong on a list any more.
    const refusedNow = before.some((x) => !x.refused && next.get(x.id)?.refused);
    if (!gone.length && !refusedNow) return;
    const mine = job.current;
    mine.must = mine.must || refusedNow;
    if (gone.length) setLeft((was) => [...was.filter((x) => !gone.some((g) => g.id === x.id)), ...gone]);
    for (const x of gone) mine.ids.add(x.id);
    mine.turn += 1; mine.tries = 0;
    clearTimeout(mine.timer); mine.timer = setTimeout(go, waiting.length ? QUIET_MORE_MS : QUIET_MS);
  }, [go]);
  const add = useCallback((row) => { queued.current.set(row.id, { id: row.id, row, refused: false }); }, []);

  // All reads were used up, and a later one of the page's own has it after all.
  useEffect(() => {
    setLeft((was) => (was.some((x) => x.failed && shown.has(x.id)) ? was.filter((x) => !(x.failed && shown.has(x.id))) : was));
  }, [shown, left]);

  return { left, tell, add };
}
