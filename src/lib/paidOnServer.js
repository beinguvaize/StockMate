import { paidOf } from './bills';
import { withTimeLimit } from './writeOutcome';

/**
 * These bill lines with what the server says is paid on them, or null when it cannot be asked
 * (offline, or it does not answer): then the payment itself brings that out. Asked before a
 * payment is sent, because the figures on the screen can be older than a payment made in
 * another tab, on another page or on another device.
 */
export async function paidOnServer(lines) {
  const ids = lines.map((l) => l.id);
  if (globalThis.navigator?.onLine === false) return null;
  try {
    const { supabase } = await import('./supabase');
    const { data, error } = await withTimeLimit(supabase.from('purchases').select('id, paid_amount, payment_type').in('id', ids));
    if (error) throw error;
    const now = new Map((data || []).map((row) => [row.id, row]));
    return ids.every((id) => now.has(id)) ? lines.map((l) => ({ ...l, ...now.get(l.id) })) : null;
  } catch (err) {
    console.error('[payments] what is paid could not be asked before paying:', err);
    return null;
  }
}

export const sumPaid = (lines) => lines.reduce((t, l) => t + paidOf(l), 0);
export const differs = (a, b) => Math.abs(a - b) > 0.005;
