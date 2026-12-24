import { useState, useEffect, useCallback, useRef } from 'react';
import { supabase } from '../lib/supabase';
import { readCacheThenRevalidate } from '../lib/offline/hookAdapter';
import { fetchAllPages } from '../lib/fetchAllPages';
import { createLateCopyGuard } from '../lib/lateCopy';
import { ONLINE_READ_TIMEOUT_MS, offlineError, timeoutError } from '../lib/needsInternet';
import { useReadOwner, focusRefresh } from './useFreshness';
import useRefetchOnFocus from './useRefetchOnFocus';

const EMPTY = Object.freeze([]);
const KEYS = ['staff_names'];

const NONE = Object.freeze({ of: null, text: null });

/** The server's list, or a throw: its own refusal, or no answer in 15 seconds. */
const fromServer = async (tenantId) => {
  let timer;
  const late = new Promise((_, no) => { timer = setTimeout(() => no(timeoutError()), ONLINE_READ_TIMEOUT_MS); });
  try {
    const res = await Promise.race([
      fetchAllPages(() => supabase.from('staff_names').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'staff_names' }),
      late,
    ]);
    if (res?.error) throw res.error;
    return res;
  } finally { clearTimeout(timer); }
};

/**
 * The shop's staff by name, for a screen that picks a person (the driver on a
 * trip, who an appointment is with): id, name, position, status. From the view
 * staff_names (20270280), never the staff record. usePayroll reads that.
 *
 * `error`: the last read of the names failed; `staff` is then the saved copy,
 * or empty. A screen with an empty list says so and offers `refetch`.
 *
 * On a local-first install the reader answers with the device's copy at once
 * (empty the first time) and asks the server afterwards; it keeps a failure of
 * that later read to itself. So the outcome is taken from the read itself,
 * whenever it comes, not from the reader.
 */
export const useStaffNames = (tenantId) => {
  const [held, setHeld] = useState({ of: null, rows: EMPTY });
  const [problem, setProblem] = useState(NONE);
  const owner = useReadOwner();
  const [lateCopy] = useState(() => createLateCopyGuard());
  const shop = useRef(tenantId);
  const turn = useRef(0);
  useEffect(() => { shop.current = tenantId; }, [tenantId]);   // before the read below

  const read = useCallback(async (opts) => {
    if (!tenantId) return;
    const mine = ++turn.current;
    const load = lateCopy.begin();
    const put = (rows) => { if (shop.current === tenantId) setHeld({ of: tenantId, rows }); };
    let answered = false;   // the reader has given its first answer
    let last;               // the server's last word: undefined none yet, null good, else the error
    const tell = () => {
      if (!answered || last === undefined || shop.current !== tenantId || turn.current !== mine) return;
      if (last) console.error('[staff names] could not be read', last);
      setProblem(last ? { of: tenantId, text: last.message || String(last) } : NONE);
    };
    try {
      const copy = await readCacheThenRevalidate(
        'staff_names',
        async () => {
          try {
            const res = await fromServer(tenantId);
            last = null;
            return res;
          } catch (err) {
            last = err || new Error('no answer');
            throw last;
          } finally { tell(); }
        },
        load.server('staff_names', put),
        { key: 'staff_names', tenantId, reuse: opts?.reuse === true, owner },
      );
      load.copy('staff_names', put)(copy);
      // Offline the reader does not ask the server at all.
      if (last === undefined && !copy?.length && typeof navigator !== 'undefined' && navigator.onLine === false) last = offlineError();
    } catch (err) {
      last = err;
    }
    answered = true;
    tell();
  }, [tenantId, owner, lateCopy]);

  useEffect(() => { read({ reuse: true }); }, [read]);
  useRefetchOnFocus(useCallback(() => focusRefresh(tenantId, KEYS, read), [tenantId, read]));

  return {
    staff: held.of === tenantId ? held.rows : EMPTY,
    error: problem.of === tenantId ? problem.text : null,
    refetch: read,
  };
};
