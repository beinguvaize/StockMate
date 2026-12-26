import { paidOf } from './bills';
import { withTimeLimit } from './writeOutcome';

/**
 * What the server says is paid on these bill lines together, or null when it cannot be asked
 * (offline, or it does not answer): then the payment itself brings that out. Asked before a
 * payment is sent, because the figures on the screen can be older than a payment made in
 * another tab, on another page or on another device.
 */
export async function paidOnServer(ids) {
  if (globalThis.navigator?.onLine === false) return null;
  try {
    const { supabase } = await import('./supabase');
    const { data, error } = await withTimeLimit(supabase.from('purchases').select('id, paid_amount').in('id', ids));
    if (error) throw error;
    const rows = (data || []).filter((row) => ids.includes(row.id));
    return new Set(rows.map((row) => row.id)).size === new Set(ids).size ? sumPaid(rows) : null;
  } catch (err) {
    console.error('[payments] what is paid could not be asked before paying:', err);
    return null;
  }
}

export const sumPaid = (lines) => (lines || []).reduce((t, l) => t + paidOf(l), 0);
export const differs = (a, b) => a !== null && b !== null && Math.abs(a - b) > 0.005;
