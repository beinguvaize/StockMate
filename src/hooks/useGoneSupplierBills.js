import { useState, useEffect, useCallback, useRef } from 'react';
import { supabase } from '../lib/supabase';
import { readGoneSupplierBills } from '../lib/goneSupplierRead';
import { usePageRead } from './usePageRead';

const NONE = Object.freeze([]);

/** Unpaid bills of suppliers no longer listed (web Dashboard). Nothing is shown until read, or when the read fails. */
export default function useGoneSupplierBills(tenantId, today) {
  const [state, setState] = useState({ for: null, gone: NONE, error: null });
  const seq = useRef(0);
  const load = useCallback(async () => {
    if (!tenantId) return;
    const mine = ++seq.current;
    try {
      const gone = await readGoneSupplierBills(supabase, tenantId, today);
      if (mine === seq.current) setState({ for: tenantId, gone, error: null });
    } catch (err) {
      console.error('[dashboard] bills of removed suppliers could not be read:', err);
      if (mine === seq.current) setState({ for: tenantId, gone: NONE, error: err.message });
    }
  }, [tenantId, today]);
  useEffect(() => { load(); }, [load]);
  usePageRead(load, { loading: !!tenantId && state.for !== tenantId, error: state.error, enabled: !!tenantId });
  return { gone: tenantId && state.for === tenantId ? state.gone : NONE, refetch: load };
}
