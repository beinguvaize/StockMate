import { useState, useEffect, useCallback, useRef } from 'react';
import { supabase } from '../lib/supabase';
import { readCacheThenRevalidate } from '../lib/offline/hookAdapter';
import { fetchAllPages } from '../lib/fetchAllPages';
import { createLateCopyGuard } from '../lib/lateCopy';
import { useReadOwner, focusRefresh } from './useFreshness';
import useRefetchOnFocus from './useRefetchOnFocus';

const EMPTY = Object.freeze([]);
const KEYS = ['staff_names'];

/**
 * The shop's staff by name, for a screen that picks a person (the driver on a
 * trip, who an appointment is with): id, name, position, status. From the view
 * staff_names (20270280), never the staff record. usePayroll reads that.
 *
 * `error`: the names could not be read; the list may be empty or a saved copy.
 */
export const useStaffNames = (tenantId) => {
  const [held, setHeld] = useState({ of: null, rows: EMPTY });
  const [error, setError] = useState(null);
  const owner = useReadOwner();
  const [lateCopy] = useState(() => createLateCopyGuard());
  const shop = useRef(tenantId);
  useEffect(() => { shop.current = tenantId; }, [tenantId]);   // before the read below

  const read = useCallback(async (opts) => {
    if (!tenantId) return;
    const load = lateCopy.begin();
    const put = (rows) => { if (shop.current === tenantId) setHeld({ of: tenantId, rows }); };
    let failed = null;
    try {
      const copy = await readCacheThenRevalidate(
        'staff_names',
        async () => {
          const res = await fetchAllPages(() => supabase.from('staff_names').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'staff_names' });
          failed = res?.error || null;
          return res;
        },
        load.server('staff_names', put),
        { key: 'staff_names', tenantId, reuse: opts?.reuse === true, owner },
      );
      load.copy('staff_names', put)(copy);
    } catch (err) {
      failed = err;
    }
    if (failed) console.error('[staff names] could not be read', failed);
    if (shop.current === tenantId) setError(failed ? failed.message || String(failed) : null);
  }, [tenantId, owner, lateCopy]);

  useEffect(() => { read({ reuse: true }); }, [read]);
  useRefetchOnFocus(useCallback(() => focusRefresh(tenantId, KEYS, read), [tenantId, read]));

  return { staff: held.of === tenantId ? held.rows : EMPTY, error, refetch: read };
};
