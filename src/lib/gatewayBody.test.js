import { describe, it, expect } from 'vitest';
import { gatewayBody } from './gatewayBody';
import { mayHaveCommitted, classifyWrite } from './serverReach';

const REST = 'https://x.supabase.co/rest/v1/rpc/process_payroll_run';
const res = (status, body, statusText = '', type = 'text/plain') =>
  new Response(body, { status, statusText, headers: { 'content-type': type } });

// What postgrest-js 2.99 does with the body: JSON.parse, else { message: body }.
const asClientError = async (r) => {
  const text = await r.text();
  try { return JSON.parse(text); } catch { return { message: text }; }
};

describe('a gateway answer keeps its status for supabase-js', () => {
  it('empty-body 502/503/504/520/524/408: the error has the status and reads "may have saved"', async () => {
    for (const [status, statusText] of [[502, 'Bad Gateway'], [503, ''], [504, 'Gateway Timeout'], [520, ''], [524, ''], [408, 'Request Timeout']]) {
      const out = await gatewayBody(res(status, '', statusText), REST);
      const err = await asClientError(out);
      expect(err.status).toBe(status);
      expect(err.message).toMatch(String(status));
      expect(mayHaveCommitted(err)).toBe(true);
      expect(classifyWrite(err).kind).toBe('UNCONFIRMED');
    }
  });

  it('a gateway text body is kept as the message; an HTML page is not', async () => {
    const t = await asClientError(await gatewayBody(res(504, 'upstream request timeout'), REST));
    expect(t).toMatchObject({ message: 'upstream request timeout', status: 504 });
    const h = await asClientError(await gatewayBody(res(502, '<html><body>502</body></html>', 'Bad Gateway', 'text/html'), REST));
    expect(h.message).toBe('502 Bad Gateway');
  });

  it("PostgREST's own JSON error, any success and non-REST calls pass untouched", async () => {
    const own = res(503, JSON.stringify({ code: 'PGRST000', message: 'Database connection error.' }), '', 'application/json');
    expect(await gatewayBody(own, REST)).toBe(own);
    const ok = res(200, '[]');
    expect(await gatewayBody(ok, REST)).toBe(ok);
    const bad = res(400, '');
    expect(await gatewayBody(bad, REST)).toBe(bad);
    const fn = res(502, '');
    expect(await gatewayBody(fn, 'https://x.supabase.co/functions/v1/payroll-run')).toBe(fn);
  });
});

describe('through postgrest-js itself (.rpc / .from)', () => {
  it('an empty-body 502 comes back as an error with status 502: "may have saved", not "Not saved"', async () => {
    const { PostgrestClient } = await import('@supabase/postgrest-js');
    const fake = async () => new Response('', { status: 502, statusText: 'Bad Gateway' });
    const bare = new PostgrestClient('https://x.supabase.co/rest/v1', { fetch: fake });
    const wrapped = new PostgrestClient('https://x.supabase.co/rest/v1', {
      fetch: (input, init) => fake(input, init).then((r) => gatewayBody(r, input)),
    });
    // Before: no status on the error, an empty message.
    const before = await bare.rpc('process_payroll_run', {});
    expect(before.error.status).toBeUndefined();
    // After: the status rides on the error itself.
    for (const call of [wrapped.rpc('process_payroll_run', {}), wrapped.from('expenses').insert({ id: 'x' })]) {
      const { error } = await call;
      expect(error.status).toBe(502);
      expect(classifyWrite(error).kind).toBe('UNCONFIRMED');
    }
  });
});
