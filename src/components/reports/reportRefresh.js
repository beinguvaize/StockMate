/**
 * After "Sync now" an open report changes all its figures together. Every read
 * of a report joins the page's group (RefreshTogether): the group reads them
 * all again and hands the new answers over in one go, or none of them.
 */
import { createContext, useContext, useEffect, useId, useRef } from 'react';

export const ReportRefresh = createContext(null);

const nothing = () => {};

/**
 * Join the group. `read()` reads again WITHOUT touching what is shown and
 * resolves to a function that shows the answer (or null: nothing to read); it
 * rejects when the answer did not come whole. `failed`: this read's own error is
 * on screen, so there are no older figures to keep.
 *
 * Returns `alone()`, to be called when this read starts on its own (another
 * period, a retry): during a refresh, or after a failed one, the group then reads
 * everything again, so rows of two moments are never shown side by side.
 * Outside a report page nothing joins and `alone` does nothing.
 */
export function useReadTogether(read, failed = false) {
  const group = useContext(ReportRefresh);
  const key = useId();
  const latest = useRef(read);
  useEffect(() => { latest.current = read; });
  useEffect(() => group?.join(key, () => latest.current()), [group, key]);
  useEffect(() => {
    if (!group || !failed) return undefined;
    group.setFailed(key, true);
    return () => group.setFailed(key, false);
  }, [group, key, failed]);
  return group?.alone || nothing;
}
