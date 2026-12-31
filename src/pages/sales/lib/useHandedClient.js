import { useEffect, useMemo, useState } from 'react';
import { supabase } from '../../../lib/supabase';
import { getRecords } from '../../../lib/offline/cache';
import { normalizeNumericRow } from '../../../lib/numeric';
import { NUMERIC_CLIENT_COLS } from '../../../lib/salesStore';
import { withStatus } from '../../../lib/serverReach';
import { withTimeLimit } from '../../../lib/writeOutcome';
import { markUnsaved } from '../../../lib/unsavedWork';

/**
 * The client an estimate or order hands to New sale with its items.
 *
 * The register takes its first client once, when it opens. When the client
 * list did not have them at that moment (a list that could not be read, an
 * old saved copy, a client added on another device) the bill opened as
 * Walk-in without a word. So the bill now opens once its client is known:
 * from the list, else this device's copy, else one short read of that one
 * client. None of these: the person is told, and chooses Try again or Walk-in.
 * Nothing here can hold a bill longer than COPY_LIMIT_MS + READ_LIMIT_MS, and
 * offline nothing is asked of the server.
 */
export const COPY_LIMIT_MS = 1000;
export const READ_LIMIT_MS = 3000;

const online = () => !(typeof navigator !== 'undefined' && navigator.onLine === false);

/** `{ client }`, or `{ why: 'offline' | 'unread' | 'missing' }`. Never throws. */
export async function findHandedClient(id, tenantId) {
  try {
    const rows = await withTimeLimit(getRecords('clients'), COPY_LIMIT_MS);
    const kept = (rows || []).find((c) => c.id === id && !c.deleted_at && (c.tenant_id == null || c.tenant_id === tenantId));
    if (kept) return { client: normalizeNumericRow(kept, NUMERIC_CLIENT_COLS) };
  } catch (err) {
    console.warn('[sales] the device copy of the clients could not be read:', err?.message || err);
  }
  if (!online()) return { why: 'offline' };
  // Given up on, the read is ended too: one left running without an answer would be
  // joined by every later try for the same client (lib/requestShare).
  const read = new AbortController();
  try {
    const { data, error } = withStatus(await withTimeLimit(
      supabase.from('clients').select('*').eq('tenant_id', tenantId).eq('id', id).is('deleted_at', null).abortSignal(read.signal).maybeSingle(),
      READ_LIMIT_MS,
    ));
    if (error) throw error;
    return data ? { client: normalizeNumericRow(data, NUMERIC_CLIENT_COLS) } : { why: 'missing' };
  } catch (err) {
    console.error('[sales] the client of the estimate or order could not be read:', err);
    return { why: 'unread' };
  } finally {
    read.abort();
  }
}

/**
 * @param {string|null} clientId  the client handed over, if any
 * @param {object[]} clients      the page's client list
 * @param {boolean} opening       the page is past its own loading and would open the bill now
 */
export function useHandedClient(clientId, { clients, tenantId, opening }) {
  const listed = clientId ? (clients || []).find((c) => c.id === clientId) || null : null;
  const [own, setOwn] = useState(null);         // the client the bill opened with
  const [walkIn, setWalkIn] = useState(false);  // the person chose Walk-in
  const [why, setWhy] = useState(null);         // could not be found: the reason
  const [turn, setTurn] = useState(0);

  const client = listed || own;
  const waiting = !!clientId && opening && !client && !walkIn;

  // Kept, so that a client who leaves the list later does not turn the bill
  // into a walk-in when the register is opened again.
  useEffect(() => { if (opening && listed) setOwn((o) => o || listed); }, [opening, listed]);

  useEffect(() => {
    if (!waiting) return undefined;
    let live = true;
    findHandedClient(clientId, tenantId).then((found) => {
      if (!live) return;
      if (found.client) setOwn(found.client); else setWhy(found.why);
    });
    return () => { live = false; };
  }, [waiting, clientId, tenantId, turn]);

  // The items are only on this screen: no update reload under them.
  useEffect(() => { markUnsaved('pos-handed-client', waiting); }, [waiting]);
  useEffect(() => () => markUnsaved('pos-handed-client', false), []);

  // The same array until one of them changes: the bill fills in the delivery address
  // again whenever its clients change, also one the cashier has cleared.
  const all = useMemo(() => (own && !listed ? [...(clients || []), own] : clients), [clients, own, listed]);

  return {
    waiting,
    why,
    clientId: client && !walkIn ? clientId : null,
    clients: all,
    retry: () => { setWhy(null); setTurn((n) => n + 1); },
    openWalkIn: () => setWalkIn(true),
  };
}
