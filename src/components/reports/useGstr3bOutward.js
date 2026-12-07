import { useCallback, useEffect, useState } from 'react';
import { supabase } from '../../lib/supabase';
import { useTenant } from '../../context/TenantContext';

/**
 * GSTR-3B outward figures straight from get_gstr3b_outward: what each bill
 * charged, returns netted, unknowns counted. The client never works outward
 * GST out itself (one rule, server-side, the same on the phone).
 *
 * `rpc` is supabase.rpc bound to the client, so tests can pass a fake.
 * Resolves to the function's JSON; a failed read THROWS with the server's
 * reason, so the screen says "could not load" instead of showing zero.
 */
export async function readGstr3bOutward(rpc, tenantId, from, to) {
  const { data, error } = await rpc('get_gstr3b_outward', { p_tenant_id: tenantId, p_from: from, p_to: to });
  if (error) throw new Error(error.message || 'Read failed');
  if (!data || typeof data !== 'object' || !data.section3_1) {
    throw new Error('GSTR-3B figures came back empty');
  }
  return data;
}

/** { outward, loading, error, refetch }; outward is null until loaded or after a failure. */
export default function useGstr3bOutward(from, to) {
  const { currentTenantId } = useTenant();
  const [outward, setOutward] = useState(null);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState(null);
  const [nonce, setNonce] = useState(0);

  useEffect(() => {
    if (!currentTenantId || !from || !to) return undefined;
    let dead = false;
    setLoading(true);
    readGstr3bOutward((fn, args) => supabase.rpc(fn, args), currentTenantId, from, to)
      .then((o) => {
        if (dead) return;
        setOutward(o);
        setError(null);
        setLoading(false);
      }, (err) => {
        if (dead) return;
        console.error('[useGstr3bOutward] get_gstr3b_outward failed:', err?.message || err, err);
        setOutward(null);
        setError(err?.message || 'Read failed');
        setLoading(false);
      });
    return () => { dead = true; };
  }, [currentTenantId, from, to, nonce]);

  const refetch = useCallback(() => setNonce((n) => n + 1), []);
  return { outward, loading, error, refetch };
}
