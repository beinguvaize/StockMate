/**
 * Cash return and refund: the server calls (20270188-89).
 *
 * Every write is one RPC; refunds need a connection (no offline queue). A
 * write that stalls reads as "could not confirm" (withTimeLimit), never as
 * not saved. Every error is handed back as it came (with its HINT code on
 * err.hint) -- never swallowed.
 */
import { restRpc, supabase } from './supabase';
import { withTimeLimit } from './writeOutcome';
import { fetchAllPages } from './fetchAllPages';

const call = async (fn, params, rpc = restRpc) => {
  try {
    const res = await withTimeLimit(rpc(fn, params));
    if (res?.error) {
      console.error(`[refund] ${fn} refused:`, res.error);
      return { error: res.error };
    }
    return { data: res?.data ?? null, error: null };
  } catch (err) {
    console.error(`[refund] ${fn} failed:`, err);
    return { error: err };
  }
};

/** Pay back credit. `id` is made once per opened dialog: a resend pays nothing. */
export async function refundClientCredit({ id, tenantId, clientId, amount, method, date, notes = null }, rpc = restRpc) {
  if (!id) return { error: new Error('The refund has no id. Close the screen and try again.') };
  const res = await call('refund_client_credit', {
    p_id: id, p_tenant_id: tenantId, p_client_id: clientId, p_amount: amount,
    p_method: method, p_date: date, p_account_id: null, p_notes: notes || null,
  }, rpc);
  if (res.error) return res;
  return { success: true, ...(res.data || {}) };
}

/** Delete a refund (owner only on the server). */
export async function deleteClientRefund({ tenantId, refundId }, rpc = restRpc) {
  const res = await call('delete_client_refund', { p_tenant_id: tenantId, p_refund_id: refundId }, rpc);
  if (res.error) return res;
  return { success: true, ...(res.data || {}) };
}

/**
 * The most that can go back (client_refund_limit). `returnValue` for an
 * unsaved return. Read-only; returns { limit } or { error }.
 */
export async function readRefundLimit({ tenantId, clientId, returnValue = null }, rpc = restRpc) {
  try {
    const { data, error } = await rpc('client_refund_limit', {
      p_tenant_id: tenantId, p_client_id: clientId,
      ...(returnValue != null ? { p_return_value: returnValue } : {}),
    });
    if (error) return { error };
    const n = data === null || data === undefined || data === '' ? NaN : Number(data);
    if (!Number.isFinite(n)) return { error: new Error('The server gave no figure.') };
    return { limit: Math.round(n * 100) / 100 };
  } catch (err) {
    return { error: err };
  }
}

// can_refund(): asked once per signed-in user per session.
const canRefundCache = new Map();
export async function readCanRefund(userId, rpc = restRpc) {
  const key = String(userId || '');
  if (canRefundCache.has(key)) return canRefundCache.get(key);
  const p = (async () => {
    try {
      const { data, error } = await rpc('can_refund', {});
      if (error) { console.error('[refund] can_refund failed:', error); return null; }
      return data === true;
    } catch (err) {
      console.error('[refund] can_refund failed:', err);
      return null;
    }
  })();
  canRefundCache.set(key, p);
  const v = await p;
  if (v === null) canRefundCache.delete(key); // unknown: ask again next time
  return v;
}
export const __resetCanRefundCache = () => canRefundCache.clear();

const COLS = 'id, tenant_id, client_id, return_id, amount, method, date, notes, source, created_at, deleted_at';

/**
 * Live refunds of one client, newest first. { rows, error }: on any failure
 * rows is null so the statement does not draw a balance missing them.
 */
export async function readClientRefunds(client, { tenantId, clientId }) {
  try {
    const res = await fetchAllPages(() => client
      .from('client_refunds').select(COLS)
      .eq('tenant_id', tenantId).eq('client_id', clientId).is('deleted_at', null)
      .order('created_at', { ascending: false }).order('id', { ascending: false }), { label: 'client_refunds' });
    if (res.error) return { rows: null, error: res.error.message || String(res.error) };
    if (!res.complete) return { rows: null, error: 'Too many refunds to read at once.' };
    return { rows: (res.data || []).map((r) => ({ ...r, amount: Number(r.amount) || 0 })), error: null };
  } catch (err) {
    return { rows: null, error: err?.message || String(err) || 'The server did not answer.' };
  }
}

/** Live refunds made with returns, for the Returns list. { rows, error }. */
export async function readReturnRefunds(client, { tenantId }) {
  try {
    const res = await fetchAllPages(() => client
      .from('client_refunds').select(COLS)
      .eq('tenant_id', tenantId).not('return_id', 'is', null).is('deleted_at', null)
      .order('id', { ascending: true }), { label: 'client_refunds' });
    if (res.error) return { rows: null, error: res.error.message || String(res.error) };
    return { rows: (res.data || []).map((r) => ({ ...r, amount: Number(r.amount) || 0 })), error: null };
  } catch (err) {
    return { rows: null, error: err?.message || String(err) };
  }
}

/** The live refund on one return, or null. */
export async function readRefundOfReturn({ tenantId, returnId }, client = supabase) {
  try {
    const { data, error } = await client.from('client_refunds').select(COLS)
      .eq('tenant_id', tenantId).eq('return_id', returnId).is('deleted_at', null).limit(1);
    if (error) return { error };
    return { refund: (data || [])[0] || null };
  } catch (err) {
    return { error: err };
  }
}

/** The value the server booked for a return: it works it out itself, whatever was sent. */
export async function readReturnValue({ tenantId, returnId }, client = supabase) {
  try {
    const { data, error } = await client.from('sales_returns').select('total_amount')
      .eq('tenant_id', tenantId).eq('id', returnId).maybeSingle();
    if (error) return { error };
    return { value: data ? Number(data.total_amount) : null };
  } catch (err) {
    return { error: err };
  }
}

/**
 * What the server knows of a bill before a return: { way, paid, back, returned }.
 * way: the GST way it was made in; paid: what was paid for its goods, or null when
 * its lines do not explain its total; back: units already returned per product;
 * returned: their value. Null only when the server has no sale_gst_way yet: the form
 * then works by the shop's setting, as before. Any other failure, also of the earlier
 * returns alone, gives `unsure`: the form's figure can differ from the one the server
 * books, and the form says so.
 */
export async function readReturnBill({ tenantId, saleId }, client = supabase, rpc = restRpc) {
  try {
    const asked = Promise.resolve(
      client.from('sales_returns').select('items, total_amount').eq('tenant_id', tenantId).eq('sale_id', saleId).is('deleted_at', null),
    ).catch((error) => ({ error }));
    const bill = await rpc('sale_gst_way', { p_sale_id: saleId, p_tenant_id: tenantId });
    // No such function yet: that is the answer, the earlier returns are not waited for.
    if (bill.error?.code === 'PGRST202') return null;
    const before = await asked;
    const row = bill.error ? null : (bill.data || [])[0];
    if (!row?.way || before.error) {
      console.error('[returns] the bill could not be read:', bill.error || before.error || 'no answer for this bill');
      return { way: row?.way || null, paid: null, back: new Map(), returned: 0, unsure: 'failed' };
    }
    const back = new Map();
    let returned = 0;
    for (const r of before.data || []) {
      returned += Number(r.total_amount) || 0;
      for (const it of Array.isArray(r.items) ? r.items : []) {
        const pid = String(it.id ?? it.productId ?? it.product_id ?? '');
        back.set(pid, (back.get(pid) || 0) + (Number(it.quantity) || 0));
      }
    }
    return { way: row.way, paid: row.paid == null ? null : Number(row.paid), back, returned };
  } catch (err) {
    console.error('[returns] the bill could not be read:', err);
    return { way: null, paid: null, back: new Map(), returned: 0, unsure: 'failed' };
  }
}

/** Sum of live refunds per return id. */
export function paidBackByReturn(rows = []) {
  const m = new Map();
  for (const r of rows || []) {
    if (!r || r.deleted_at || !r.return_id) continue;
    m.set(String(r.return_id), Math.round(((m.get(String(r.return_id)) || 0) + (Number(r.amount) || 0)) * 100) / 100);
  }
  return m;
}
