import { useCallback, useEffect, useRef, useState } from 'react';
import { fetchPayRun } from '../lib/payRunClient';
import { usePageRead } from './usePageRead';

/**
 * The server's pay figures for a window, kept current.
 *
 *   const { data, loading, error, reload, retry } = usePayRunPreview({ tenantId, from, to, ... })
 *
 * `data` is what lib/payRunClient returns. It is kept while a newer request is
 * in flight (so typing a bonus does not blank the table) and dropped when the
 * window itself changes (so one month's figures never sit under another's
 * heading). Only the newest answer is ever applied.
 *
 * `version` is anything that changes when the inputs on the server change: a
 * saved attendance batch, a saved or deleted pay run, an edited employee.
 */
export function usePayRunPreview({ tenantId, from, to, includeOnLeave = [], adjustments = {}, enabled = true, version = 0, debounceMs = 0 }) {
  const [state, setState] = useState({ data: null, loading: !!enabled, error: null, key: null });
  const seq = useRef(0);
  const windowKey = `${tenantId}|${from}|${to}`;
  const inputsKey = JSON.stringify([includeOnLeave, adjustments]);

  const flying = useRef(null);      // { ask, promise } of the newest request still out

  const ask = useCallback(async () => {
    if (!enabled || !tenantId || !from || !to || to < from) {
      setState((s) => ({ ...s, loading: false }));
      return null;
    }
    const mine = ++seq.current;
    setState((s) => ({ data: s.key === windowKey ? s.data : null, loading: true, error: null, key: windowKey }));
    try {
      const data = await fetchPayRun({ tenantId, from, to, includeOnLeave, adjustments });
      if (mine === seq.current) setState({ data, loading: false, error: null, key: windowKey });
      return data;
    } catch (error) {
      console.error('[payroll] payroll-run failed:', error);
      if (mine === seq.current) setState((s) => ({ ...s, loading: false, error }));
      return null;
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [enabled, windowKey, inputsKey]);

  /** Ask now, whatever is out: the inputs on the server may just have changed. */
  const run = useCallback(() => {
    const mine = { ask, promise: ask() };
    flying.current = mine;
    return mine.promise.finally(() => { if (flying.current === mine) flying.current = null; });
  }, [ask]);

  /** "Try again": joins the same question if it is already out, so clicks never pile up. */
  const retry = useCallback(() => (flying.current?.ask === ask ? flying.current.promise : run()), [ask, run]);

  useEffect(() => {
    if (!debounceMs) { run(); return undefined; }
    const t = setTimeout(run, debounceMs);
    return () => clearTimeout(t);
  }, [run, version, debounceMs]);

  // Refresh now in the web top bar, and its "Last updated" (lib/refreshNow).
  usePageRead(run, { loading: state.loading, error: state.error, enabled: !!enabled && !!tenantId });
  const current = state.key === windowKey ? state.data : null;
  return { data: current, loading: state.loading, error: state.error, reload: run, retry };
}

export default usePayRunPreview;
