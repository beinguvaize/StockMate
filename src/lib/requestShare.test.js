import { describe, it, expect, afterEach, vi } from 'vitest';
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

describe('a request that would go out as nobody while a sign-in is stored here', () => {
  const stored = JSON.stringify({ access_token: 'a', refresh_token: 'r', user: { id: 'u1' } });
  const keep = (raw) => vi.stubGlobal('window', { localStorage: { getItem: (k) => (k === 'sm-auth-token' ? raw : null) } });
  const nobody = auth('anon');
  const ask = (url, init) => { const w = wire(); const s = createRequestShare({ fetchImpl: w.fetchImpl }); const p = s.fetch(url, init); p.catch(() => {}); return { p, s, sent: w.calls.length }; };
  afterEach(() => vi.unstubAllGlobals());

  it('is not sent: read, call or write, it fails as no connection does', async () => {
    keep(stored);
    for (const [url, init] of [
      [`${U}/clients?tenant_id=eq.A`, nobody],
      [`${U}/clients?tenant_id=eq.A`, { headers: new Headers(nobody.headers) }],
      [`${U}/clients?tenant_id=eq.A`, { ...nobody, signal: new AbortController().signal }],
      [`${U}/rpc/phone_sync_probe`, { ...nobody, method: 'POST' }],
      [`${U}/clients?id=eq.1`, { ...nobody, method: 'PATCH' }],
    ]) {
      const { p, s, sent } = ask(url, init);
      expect(sent).toBe(0);
      expect(s.writesInFlight).toBe(0);
      await expect(p).rejects.toMatchObject({ name: 'TypeError', message: 'Failed to fetch' });
    }
  });

  it('with the person\'s own token it is sent, run out or not', () => {
    keep(stored);
    expect(ask(`${U}/clients`, auth('t1')).sent).toBe(1);
  });

  it('signing in, signing up, a code, a password reset, renewing, signing out, functions and files are sent', () => {
    keep(stored);
    const base = 'https://x.supabase.co';
    for (const path of ['auth/v1/token?grant_type=password', 'auth/v1/token?grant_type=refresh_token', 'auth/v1/signup', 'auth/v1/otp', 'auth/v1/verify',
      'auth/v1/recover', 'auth/v1/resend', 'auth/v1/logout?scope=global', 'auth/v1/health', 'functions/v1/create-tenant', 'storage/v1/object/x']) {
      expect([path, ask(`${base}/${path}`, { ...nobody, method: 'POST' }).sent]).toEqual([path, 1]);
    }
  });

  it('no sign-in stored, a broken one, or storage that cannot be read: sent as before', () => {
    for (const raw of [null, '', 'not json', '{"access_token":"a"', 'null', '{}', JSON.stringify({ access_token: 'a', user: { id: 'u1' } })]) {
      keep(raw);
      expect([raw, ask(`${U}/clients`, nobody).sent]).toEqual([raw, 1]);
    }
    vi.stubGlobal('window', { get localStorage() { throw new Error('SecurityError'); } });
    expect(ask(`${U}/clients`, nobody).sent).toBe(1);
  });

  it('a read is given to nobody once its person has left; a save always gets its answer', async () => {
    const user = (id) => JSON.stringify({ access_token: 'a', refresh_token: 'r', user: { id } });
    for (const [then, given] of [[user('u1'), true], [user('u2'), false], [null, false]]) {
      const w = wire();
      const s = createRequestShare({ fetchImpl: w.fetchImpl });
      keep(user('u1'));
      const reads = [s.fetch(`${U}/clients`, auth('t1')), s.fetch(`${U}/clients?x=1`, { ...auth('t1'), signal: new AbortController().signal })];
      const save = s.fetch(`${U}/rpc/process_sale`, { ...auth('t1'), method: 'POST' });
      keep(then);
      for (const c of w.calls) c.resolve([{ id: 'C1' }]);
      for (const r of reads) {
        if (given) expect(await (await r).json()).toEqual([{ id: 'C1' }]);
        else await expect(r).rejects.toThrow('Failed to fetch');
      }
      expect((await save).status).toBe(200);
    }
  });
});
