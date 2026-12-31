import { useCallback, useEffect, useRef, useState } from 'react';
import { supabase } from '../../lib/supabase';
import { useTenant } from '../../context/TenantContext';
import { useReadTogether } from './reportRefresh';

/**
 * GST return figures straight from the server, one rule for web and phone:
 *   get_gstr3b_outward  GSTR-3B 3.1: what each bill charged, returns netted
 *   get_gstr3b_inward   GSTR-3B 4:   GST each purchase bill saved, returns reversed
 *   get_gstr1_outward   GSTR-1:      one entry per bill, the same rule as 3.1
 *   get_gstr3b_setoff   GSTR-3B 6.1: credit set-off (Sec 49 / Rule 88A) and
 *                       the net tax to pay in cash, per head
 * Anything the books cannot tell is counted, never guessed. The client never
 * works GST out itself.
 *
 * `rpc` is supabase.rpc bound to the client, so tests can pass a fake.
 * Resolves to the function's JSON; a failed read THROWS with the server's
 * reason, so the screen says "could not load" instead of showing zero.
 */
async function readGst(rpc, fn, tenantId, from, to, ok, emptyMsg) {
  const { data, error } = await rpc(fn, { p_tenant_id: tenantId, p_from: from, p_to: to });
  if (error) throw new Error(error.message || 'Read failed');
  if (!data || typeof data !== 'object' || !ok(data)) throw new Error(emptyMsg);
  return data;
}

export const readGstr3bOutward = (rpc, tenantId, from, to) =>
  readGst(rpc, 'get_gstr3b_outward', tenantId, from, to, (d) => !!d.section3_1, 'GSTR-3B figures came back empty');

export const readGstr3bInward = (rpc, tenantId, from, to) =>
  readGst(rpc, 'get_gstr3b_inward', tenantId, from, to, (d) => !!d.itc, 'GSTR-3B input tax came back empty');

export const readGstr1Outward = (rpc, tenantId, from, to) =>
  readGst(rpc, 'get_gstr1_outward', tenantId, from, to, (d) => Array.isArray(d.bills) && !!d.totals, 'GSTR-1 figures came back empty');

export const readGstr3bSetoff = (rpc, tenantId, from, to) =>
  readGst(rpc, 'get_gstr3b_setoff', tenantId, from, to,
    (d) => !!d.cash && !!d.liability && d.cash_total !== undefined && d.cash_total !== null, 'GSTR-3B tax to pay came back empty');

/** { data, loading, error, refetch }; data is null until loaded or after a failure. */
function useGstRead(read, label, from, to) {
  const { currentTenantId } = useTenant();
  const [data, setData] = useState(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState(null);
  const [nonce, setNonce] = useState(0);
  // The latest answer wins: a read on its way when a refresh was shown is older.
  const turn = useRef(0);
  const ask = () => read((fn, args) => supabase.rpc(fn, args), currentTenantId, from, to);
  const alone = useReadTogether(async () => {
    if (!currentTenantId || !from || !to) return null;
    const next = await ask();
    return () => { turn.current += 1; setData(next); setError(null); setLoading(false); };
  }, !!error);

  useEffect(() => {
    if (!currentTenantId || !from || !to) return undefined;
    let dead = false;
    const mine = ++turn.current;
    setLoading(true);
    alone();
    ask()
      .then((o) => {
        if (dead || mine !== turn.current) return;
        setData(o);
        setError(null);
        setLoading(false);
      }, (err) => {
        if (dead || mine !== turn.current) return;
        console.error(`[gst] ${label} failed:`, err?.message || err, err);
        setData(null);
        setError(err?.message || 'Read failed');
        setLoading(false);
      });
    return () => { dead = true; };
  }, [currentTenantId, from, to, nonce, read, label]);

  const refetch = useCallback(() => setNonce((n) => n + 1), []);
  return { data, loading, error, refetch };
}

/** { outward, loading, error, refetch } */
export default function useGstr3bOutward(from, to) {
  const { data, ...rest } = useGstRead(readGstr3bOutward, 'get_gstr3b_outward', from, to);
  return { outward: data, ...rest };
}

/** { inward, loading, error, refetch } */
export function useGstr3bInward(from, to) {
  const { data, ...rest } = useGstRead(readGstr3bInward, 'get_gstr3b_inward', from, to);
  return { inward: data, ...rest };
}

/** { gstr1, loading, error, refetch } */
export function useGstr1Outward(from, to) {
  const { data, ...rest } = useGstRead(readGstr1Outward, 'get_gstr1_outward', from, to);
  return { gstr1: data, ...rest };
}

/** { setoff, loading, error, refetch } */
export function useGstr3bSetoff(from, to) {
  const { data, ...rest } = useGstRead(readGstr3bSetoff, 'get_gstr3b_setoff', from, to);
  return { setoff: data, ...rest };
}
