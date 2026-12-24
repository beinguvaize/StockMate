import { useEffect, useState } from 'react';
import { pageReads } from '../lib/refreshNow';

/**
 * A read the shared store does not hold (the ledger, the Day Book, reports,
 * the Dashboard's balances, KPIs and P&L...) joins the web top bar's
 * "Refresh now" while its screen is mounted, and its last successful read
 * counts towards the menu's "Last updated" (lib/refreshNow).
 *
 *   usePageRead(refetch, { loading, error, enabled })
 *
 * `refetch` re-reads (it may return a promise); `loading` and `error` are the
 * hook's own state, so a read is only counted as done when it is SEEN to
 * finish without an error. `enabled: false` (no shop, or a hook handed no
 * tenant on purpose) takes it out.
 */
export function usePageRead(refetch, { loading = false, error = null, enabled = true } = {}) {
  const [reader] = useState(() => pageReads.createReader());
  useEffect(() => { reader.report({ refetch, loading, error }); }, [reader, refetch, loading, error]);
  useEffect(() => (enabled ? pageReads.addReader(reader) : undefined), [reader, enabled]);
}
