import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import {
  queuedPaymentDeletes, leftTheQueue, readClientReceipts, runPaymentWrite, mayHaveSaved,
} from './paymentActions';
import { PaymentActionsCell, STICKY_ACTIONS } from './PaymentRowMenu';
import { scrollDetaches } from '../ui/RowMenu';
import { withTimeLimit, classifyWriteFailure } from '../../lib/writeOutcome';
import { buildClientStatement, closingBalance } from '../../lib/clientStatement';

globalThis.React = React;

/**
 * The Client Account page's Edit / Delete payment menu: the faults found when
 * the owner reported it "not working" (desktop delete that came back, actions
 * stuck greyed, ⋮ off-screen, no time limit, only 50 receipts read).
 */

const T = 'shop-a';
const target = { id: 'p1', amount: 3000, date: '2026-11-02', method: 'CASH', methodLabel: 'Cash', notes: '' };
const delOp = (id, extra = {}) => ({
  opId: `op-${id}`, type: 'rpc', table: 'delete_client_payment',
  payload: { p_tenant_id: T, p_payment_id: id }, status: 'PENDING', attempts: 0, ...extra,
});

describe('desktop: a queued delete is "Deleting…", not deleted', () => {
  it('reads a queued delete as pending for its payment, ignoring other ops and other shops', () => {
    const q = queuedPaymentDeletes([
      delOp('p1'),
      delOp('p9', { payload: { p_tenant_id: 'shop-b', p_payment_id: 'p9' } }),
      { opId: 'x', type: 'rpc', table: 'settle_client_payment', payload: { p_tenant_id: T, p_id: 'p2' } },
    ], T);
    expect([...q.pending.keys()]).toEqual(['p1']);
    expect(q.refused.size).toBe(0);
  });

  it('the row shows "Deleting…" with no ⋮ while the delete waits for the sync', () => {
    const html = renderToStaticMarkup(<table><tbody><tr>
      <PaymentActionsCell target={target} deleting cur="₹" onEdit={() => {}} onDelete={() => {}} />
    </tr></tbody></table>);
    expect(html).toContain('Deleting…');
    expect(html).not.toContain('Payment actions');
  });

  it('a delete that was only tried over a dropped connection is still pending, not refused', () => {
    const q = queuedPaymentDeletes([delOp('p1', { lastError: 'TypeError: Failed to fetch', attempts: 1 })], T);
    expect(q.pending.has('p1')).toBe(true);
    expect(q.refused.size).toBe(0);
  });

  it('once the op leaves the queue (the sync sent it) the page knows to re-read that receipt', () => {
    const watched = new Set(['p1', 'p2']);
    const after = queuedPaymentDeletes([delOp('p2')], T);
    expect(leftTheQueue(watched, after)).toEqual(['p1']);
  });

  it('a delete the server refused comes back with the server\'s own reason', () => {
    const q = queuedPaymentDeletes([
      delOp('p1', { lastError: 'payment not found or already deleted', attempts: 1 }),
      delOp('p2', { lastError: 'permission denied', status: 'FAILED', attempts: 6 }),
    ], T);
    expect(q.pending.size).toBe(0);                 // no "Deleting…": the row is back with its ⋮
    expect(q.refused.get('p1')).toMatchObject({ reason: 'payment not found or already deleted', final: false });
    expect(q.refused.get('p2')).toMatchObject({ reason: 'permission denied', final: true });
  });
});

describe('the ⋮ column stays on screen', () => {
  it('the actions cell is sticky on the right and carries a background', () => {
    expect(STICKY_ACTIONS).toMatch(/\bsticky\b/);
    expect(STICKY_ACTIONS).toMatch(/\bright-0\b/);
    expect(STICKY_ACTIONS).toMatch(/\bbg-surface\b/);
    const html = renderToStaticMarkup(<table><tbody><tr>
      <PaymentActionsCell target={target} cur="₹" onEdit={() => {}} onDelete={() => {}} className="px-3" />
    </tr></tbody></table>);
    expect(html).toMatch(/<td class="[^"]*px-3[^"]*sticky right-0[^"]*bg-surface/);
    expect(html).toContain('Payment actions');
  });

  it('the menu closes only for a scroll that moves its button', () => {
    const button = {};
    const tableBox = { contains: (n) => n === button };
    const otherBox = { contains: () => false };
    expect(scrollDetaches(tableBox, button)).toBe(true);    // the statement scrolled sideways
    expect(scrollDetaches(otherBox, button)).toBe(false);   // a list elsewhere on the page
    expect(scrollDetaches({ contains: () => true }, button)).toBe(true);   // the page (document)
  });
});

describe('a payment edit or delete has a time limit', () => {
  it('after 15 s it is "could not confirm" (may have saved), never "Not saved"', async () => {
    vi.useFakeTimers();
    try {
      const onFail = vi.fn();
      const run = runPaymentWrite(async () => {
        try {
          await withTimeLimit(new Promise(() => {}));       // the server never answers
        } catch (err) { return { success: false, error: err }; }
        return { success: true };
      }, { onFail, noun: 'delete' });
      await vi.advanceTimersByTimeAsync(15000);
      expect(await run).toBe(false);
      const err = onFail.mock.calls[0][0];
      expect(mayHaveSaved(err)).toBe(true);
      expect(classifyWriteFailure(err, { noun: 'delete' }).title).not.toMatch(/Not saved/);
    } finally {
      vi.useRealTimers();
    }
  });

  it('a quick answer passes straight through', async () => {
    await expect(withTimeLimit(Promise.resolve({ data: 5, error: null }), 15000)).resolves.toEqual({ data: 5, error: null });
  });
});

/** A fake PostgREST builder that pages `all` by .range(). */
function fakeClient(all, { failAt = null } = {}) {
  const calls = [];
  const builder = (table) => {
    const q = {
      select: () => q, eq: () => q, is: () => q, order: () => q, in: () => Promise.resolve({ data: [], error: null }),
      range: (from, to) => {
        calls.push([table, from, to]);
        if (failAt !== null && from >= failAt) return Promise.resolve({ data: null, error: { message: 'Failed to fetch' } });
        return Promise.resolve({ data: all.slice(from, to + 1), error: null });
      },
    };
    return q;
  };
  return { from: builder, calls };
}

const receipts = (n) => Array.from({ length: n }, (_, i) => ({
  id: `r${String(i).padStart(4, '0')}`, client_id: 'c1', tenant_id: T, amount: 10,
  date: `2026-${String(1 + (i % 9)).padStart(2, '0')}-10`, payment_method: 'CASH', created_at: `2026-01-01T00:00:${String(i % 60).padStart(2, '0')}Z`,
}));

describe('every receipt is read, not the newest 50', () => {
  it('1,200 receipts all reach the statement and the closing balance counts every one', async () => {
    const client = fakeClient(receipts(1200));
    const { rows, error } = await readClientReceipts(client, { tenantId: T, clientId: 'c1' });
    expect(error).toBeNull();
    expect(rows).toHaveLength(1200);
    expect(client.calls.filter(([t]) => t === 'client_payments')).toHaveLength(2);   // paged, 1000 at a time
    const st = buildClientStatement({ client: { id: 'c1' }, paymentHistory: rows });
    expect(st.filter((r) => r.type === 'PAYMENT')).toHaveLength(1200);
    expect(closingBalance(st)).toBe(-12000);
  });

  it('a read that fails part-way gives no receipts and the reason, never a short list', async () => {
    const { rows, error } = await readClientReceipts(fakeClient(receipts(1200), { failAt: 1000 }), { tenantId: T, clientId: 'c1' });
    expect(rows).toBeNull();
    expect(error).toBe('Failed to fetch');
  });

  it('an offline throw is reported the same way', async () => {
    const broken = { from: () => { throw new Error('Failed to fetch'); } };
    expect(await readClientReceipts(broken, { tenantId: T, clientId: 'c1' })).toEqual({ rows: null, error: 'Failed to fetch' });
  });
});
