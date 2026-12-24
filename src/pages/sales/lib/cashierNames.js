/**
 * The Cashier name on a bill in Sales history.
 *
 * A bill rung up by an account whose home shop is another one (a global admin
 * working inside this shop) has an author id that is not in this shop's staff
 * list. Its name is asked of the server (get_cashier_names, SECURITY DEFINER).
 *
 * The rules:
 *   - One id rule for both the lookup and the label (cashierIdOf).
 *   - An id is asked at most once while the list is open. The local-first
 *     store hands a new `sales` array on every cache/network/realtime update;
 *     an answer is never dropped because of that, and no duplicate request is
 *     sent. Only an answer that arrives after the list is closed is ignored.
 *   - An id the server answered with no row is not asked again (no loop).
 *   - A failed lookup is logged with the real error (console.warn, no toast)
 *     and that id may be asked again on a later refresh.
 *   - Last resort label: the first 6 characters of the id.
 */
import { useState, useEffect, useCallback, useRef } from 'react';
import { supabase } from '../../../lib/supabase';

/** The account a bill is shown under. */
export const cashierIdOf = (sale) => sale?.bookedBy || sale?.salesRepId || sale?.user_id || null;

/** Ids on these bills that staff cannot name and that have not been asked yet. */
export function idsToAsk(sales, staff, asked) {
  const known = new Set((staff || []).map((u) => u.id));
  const out = new Set();
  for (const s of sales || []) {
    const id = cashierIdOf(s);
    if (id && !known.has(id) && !asked.has(id)) out.add(id);
  }
  return [...out];
}

/** The label: staff name/email, then the server's answer, then the short code. */
export function cashierLabel(sale, staff, extra) {
  const uid = cashierIdOf(sale);
  if (!uid) return null;
  const s = (staff || []).find((u) => u.id === uid);
  if (s?.name || s?.email) return s.name || s.email;
  const x = extra?.[uid];
  if (x?.name || x?.email) return x.name || x.email;
  return String(uid).slice(0, 6);
}

/** `nameOf(sale)` for a list of bills. */
export function useCashierNames(sales, staff) {
  const [extra, setExtra] = useState({}); // id -> { name, email }
  const asked = useRef(new Set());        // asked, answered or in flight
  const mounted = useRef(true);

  useEffect(() => {
    mounted.current = true;
    return () => { mounted.current = false; };
  }, []);

  useEffect(() => {
    const ids = idsToAsk(sales, staff, asked.current);
    if (!ids.length) return;
    ids.forEach((id) => asked.current.add(id));
    const failed = (err) => {
      // Let a later refresh try these again; say why this one failed.
      ids.forEach((id) => asked.current.delete(id));
      console.warn('[sales] cashier name lookup failed:', err?.message || err, err);
    };
    Promise.resolve()
      .then(() => supabase.rpc('get_cashier_names', { user_ids: ids }))
      .then(({ data, error }) => {
        if (error) { failed(error); return; }
        if (!mounted.current || !Array.isArray(data) || !data.length) return;
        setExtra((prev) => {
          const next = { ...prev };
          for (const row of data) next[row.id] = { name: row.name, email: row.email };
          return next;
        });
      })
      .catch(failed);
  }, [sales, staff]);

  return useCallback((sale) => cashierLabel(sale, staff, extra), [staff, extra]);
}
