import { describe, it, expect } from 'vitest';
import { createRequestShare, requestKey, isRead } from './requestShare.js';

const U = 'https://x.supabase.co/rest/v1';
const auth = (tok) => ({ headers: { Authorization: `Bearer ${tok}`, apikey: 'anon' } });

/** A transport whose answers are released by hand, counting what reached it. */
function wire() {
  const calls = [];
  const fetchImpl = (input, init = {}) => new Promise((resolve, reject) => {
    calls.push({ input, init, resolve: (body) => resolve(new Response(JSON.stringify(body), { status: 200 })), reject });
  });
  return { calls, fetchImpl };
}

describe('request share', () => {
  it('two identical reads in flight together are one request; each caller can read the body', async () => {
    const w = wire();
    const s = createRequestShare({ fetchImpl: w.fetchImpl });
    const a = s.fetch(`${U}/clients?select=*&tenant_id=eq.A&order=name.asc`, auth('t1'));
    const b = s.fetch(`${U}/clients?order=name.asc&tenant_id=eq.A&select=*`, auth('t1'));   // params in another order
    expect(w.calls).toHaveLength(1);
    w.calls[0].resolve([{ id: 'C1' }]);
    expect(await (await a).json()).toEqual([{ id: 'C1' }]);
    expect(await (await b).json()).toEqual([{ id: 'C1' }]);
  });

  it('never serves an answer after it arrived: the next read goes to the server', async () => {
    const w = wire();
    const s = createRequestShare({ fetchImpl: w.fetchImpl });
    const a = s.fetch(`${U}/clients?tenant_id=eq.A`, auth('t1'));
    w.calls[0].resolve([{ id: 'C1' }]);
    await a;
    s.fetch(`${U}/clients?tenant_id=eq.A`, auth('t1'));
    expect(w.calls).toHaveLength(2);
  });

  it("another shop's or another user's read never joins", () => {
    const w = wire();
    const s = createRequestShare({ fetchImpl: w.fetchImpl });
    s.fetch(`${U}/clients?tenant_id=eq.A`, auth('t1'));
    s.fetch(`${U}/clients?tenant_id=eq.B`, auth('t1'));
    s.fetch(`${U}/clients?tenant_id=eq.A`, auth('t2'));
    s.fetch(`${U}/clients?tenant_id=eq.A`, { headers: { ...auth('t1').headers, Range: '0-999' } });
    expect(w.calls).toHaveLength(4);
  });

  it('a write drops pending shares, before it is sent and when it answers', async () => {
    const w = wire();
    const s = createRequestShare({ fetchImpl: w.fetchImpl });
    s.fetch(`${U}/sales?tenant_id=eq.A`, auth('t1'));                       // 0: read before the save
    const save = s.fetch(`${U}/rpc/process_sale`, { method: 'POST', ...auth('t1') });   // 1
    s.fetch(`${U}/sales?tenant_id=eq.A`, auth('t1'));                       // 2: must NOT join 0
    expect(w.calls).toHaveLength(3);
    w.calls[1].resolve(null);
    await save;
    s.fetch(`${U}/sales?tenant_id=eq.A`, auth('t1'));                       // 3: must NOT join 2
    expect(w.calls).toHaveLength(4);
    s.fetch(`${U}/sales?tenant_id=eq.A`, { method: 'PATCH', ...auth('t1') });
    expect(w.calls).toHaveLength(5);
  });

  it('read RPCs (get_*) neither share nor invalidate; an explicit refresh invalidates', () => {
    const w = wire();
    const s = createRequestShare({ fetchImpl: w.fetchImpl });
    s.fetch(`${U}/clients?tenant_id=eq.A`, auth('t1'));
    s.fetch(`${U}/rpc/get_dashboard_kpis`, { method: 'POST', ...auth('t1') });
    s.fetch(`${U}/clients?tenant_id=eq.A`, auth('t1'));
    expect(w.calls).toHaveLength(2);                                        // the read was joined
    s.invalidate();
    s.fetch(`${U}/clients?tenant_id=eq.A`, auth('t1'));
    expect(w.calls).toHaveLength(3);
  });

  it('a caller with its own abort signal is never shared, and a failed read is not kept', async () => {
    const w = wire();
    const s = createRequestShare({ fetchImpl: w.fetchImpl });
    const ctl = new AbortController();
    s.fetch(`${U}/clients?tenant_id=eq.A`, { ...auth('t1'), signal: ctl.signal });
    s.fetch(`${U}/clients?tenant_id=eq.A`, auth('t1'));
    expect(w.calls).toHaveLength(2);
    const failed = s.fetch(`${U}/sales?tenant_id=eq.A`, auth('t1'));
    w.calls[2].reject(new TypeError('Failed to fetch'));
    await expect(failed).rejects.toThrow('Failed to fetch');
    s.fetch(`${U}/sales?tenant_id=eq.A`, auth('t1'));
    expect(w.calls).toHaveLength(4);
  });

  it('keys and read detection', () => {
    expect(requestKey(`${U}/a?b=1&a=2`, {})).toBe(requestKey(`${U}/a?a=2&b=1`, {}));
    expect(isRead(`${U}/rpc/get_pl_ranged`, { method: 'POST' })).toBe(true);
    expect(isRead(`${U}/rpc/process_sale`, { method: 'POST' })).toBe(false);
    expect(isRead(`${U}/sales`, { method: 'DELETE' })).toBe(false);
    expect(isRead(`${U}/sales`, {})).toBe(true);
  });
});

describe('writes in flight', () => {
  it('counts a save from send to answer', async () => {
    const w = wire();
    const s = createRequestShare({ fetchImpl: w.fetchImpl });
    const save = s.fetch(`${U}/rpc/process_sale`, { method: 'POST' });
    s.fetch(`${U}/clients`, {});
    expect(s.writesInFlight).toBe(1);
    w.calls[0].resolve(null);
    await save;
    expect(s.writesInFlight).toBe(0);
  });
});
