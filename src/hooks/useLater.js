import { useCallback, useEffect, useRef } from 'react';

/**
 * later(fn, ms): run `fn` after `ms`, once. A new call replaces the one still
 * waiting; cancel() drops it; and nothing runs once the component is gone, also
 * when the call itself comes after it has gone (an answer that arrived late).
 */
export function useLater() {
  const timer = useRef(null);
  const here = useRef(true);
  const cancel = useCallback(() => clearTimeout(timer.current), []);
  const later = useCallback((fn, ms) => {
    clearTimeout(timer.current);
    if (here.current) timer.current = setTimeout(fn, ms);
  }, []);
  useEffect(() => {
    here.current = true;
    return () => { here.current = false; clearTimeout(timer.current); };
  }, []);
  return [later, cancel];
}
