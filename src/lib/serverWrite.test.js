import { describe, it, expect } from 'vitest';
import { mayHaveCommitted, classifyWrite, NOT_RUN_TEXT, withStatus } from './serverReach';
import { classifyWriteFailure } from './writeOutcome';

// A write that failed: did it maybe commit? A bare gateway answer used to
// read "Not saved" (lib/writeOutcome alone, which is not changed).
describe('a failed write that may have committed', () => {
  const gateway504 = { message: 'upstream request timeout' };          // supabase-js, non-JSON body
  const status504 = { message: 'Gateway Timeout', status: 504 };
  const status502 = { message: '<html>502 Bad Gateway</html>', status: 502 };

  it('the gateway answered for a stalled server: may have committed', () => {
    for (const e of [gateway504, status504, status502, { message: 'no healthy upstream' }, { status: 503, message: '' }]) {
      expect(mayHaveCommitted(e)).toBe(true);
      const f = classifyWrite(e, { noun: 'expense' });
      expect(f.kind).toBe('UNCONFIRMED');
      expect(f.maySaved).toBe(true);
      expect(f.title).toBe("Couldn't confirm this expense");
      expect(f.title).not.toMatch(/not saved/i);
    }
    // The old rule said "Not saved" for the same error: the reason for this file.
    expect(classifyWriteFailure(gateway504).title).toBe('Not saved');
  });

  it('no answer at all: may have committed (the old rule, unchanged)', () => {
    for (const e of [new TypeError('Failed to fetch'), new Error('Request timed out. Check your connection.'), 'NetworkError when attempting to fetch resource']) {
      expect(mayHaveCommitted(e)).toBe(true);
      expect(classifyWrite(e).maySaved).toBe(true);
    }
  });

  it('the server said it did not run it: nothing saved, say so plainly', () => {
    for (const e of [
      { code: 'PGRST003', message: 'Timed out acquiring connection from connection pool.' },
      { code: '57014', message: 'canceling statement due to statement timeout' },
      { status: 429, message: 'Too many requests' },
    ]) {
      expect(mayHaveCommitted(e)).toBe(false);
      const f = classifyWrite(e);
      expect(f.maySaved).toBe(false);
      expect(f.title).toBe('Not saved');
      expect(f.detail).toBe(NOT_RUN_TEXT);
    }
  });

  it('PGRST001 is a connection that broke during the statement: may have committed', () => {
    // PostgREST Error.hs: code (SQL.ClientError _) = "PGRST001", reached via
    // SessionUsageError (QueryError ...), i.e. after the statement was sent.
    for (const e of [
      { code: 'PGRST001', message: 'Database client error. Retrying the connection.', status: 503 },
      { code: '08006', message: 'connection failure' },
    ]) {
      expect(mayHaveCommitted(e)).toBe(true);
      expect(classifyWrite(e).kind).toBe('UNCONFIRMED');
    }
    // PGRST000/002 (could not connect) and 003 (no pool slot) never ran it.
    for (const c of ['PGRST000', 'PGRST002', 'PGRST003']) expect(mayHaveCommitted({ code: c, status: 503 })).toBe(false);
  });

  it('any 5xx or 408 with no PostgREST/SQLSTATE code: may have committed', () => {
    for (const status of [500, 502, 503, 504, 520, 522, 524, 408]) {
      expect(mayHaveCommitted({ message: '', status })).toBe(true);
      expect(classifyWrite({ message: '', status }).kind).toBe('UNCONFIRMED');
    }
    // A 500 the database itself answered has a code: its own words.
    expect(mayHaveCommitted({ code: 'P0001', status: 500, message: 'Amount must be more than 0' })).toBe(false);
    // 4xx without a code (other than 408) is a refusal.
    expect(mayHaveCommitted({ message: 'Bad request', status: 400 })).toBe(false);
  });

  it('an empty message never shows "[object Object]"', () => {
    for (const e of [{ message: '' }, {}, { message: { nested: true } }]) {
      const f = classifyWrite(e);
      expect(f.detail).not.toMatch(/object Object/);
      expect(f.detail.length).toBeGreaterThan(0);
    }
    expect(classifyWrite({ message: '', status: 502 }).detail).toBe('The server did not answer.');
  });

  it('a refusal by the database keeps its own words', () => {
    const rls = { code: '42501', message: 'new row violates row-level security policy for table "expenses"' };
    const raised = { code: 'P0001', message: 'Amount must be more than 0' };
    const dup = { code: '23505', message: 'duplicate key value violates unique constraint "expenses_pkey"' };
    for (const e of [rls, raised, dup]) {
      expect(mayHaveCommitted(e)).toBe(false);
      expect(classifyWrite(e)).toEqual(classifyWriteFailure(e));
    }
    // A database message that happens to contain "timeout" but has a code is
    // the server's own answer, not the gateway's.
    expect(mayHaveCommitted({ code: 'P0001', message: 'Pay run timeout window closed' })).toBe(false);
  });

  it('nothing failed, or a write held back on this device: not "may have committed"', () => {
    expect(mayHaveCommitted(null)).toBe(false);
    expect(mayHaveCommitted(undefined)).toBe(false);
    expect(mayHaveCommitted({ code: 'LOCAL_WRITE_FAILED', message: 'IndexedDB quota' })).toBe(false);
    expect(mayHaveCommitted({ code: 'BILL_NOT_UPLOADED', message: 'The bill is still waiting to upload' })).toBe(false);
  });

  it('string reasons (vehicle stock moves) are read the same way', () => {
    expect(mayHaveCommitted('upstream request timeout')).toBe(true);
    expect(mayHaveCommitted('Not enough stock in the van')).toBe(false);
  });
});

describe('withStatus: the status supabase-js keeps on the result', () => {
  it('adds a missing status to the error and returns the same result', () => {
    const res = { data: null, error: { message: '' }, status: 502 };
    expect(withStatus(res)).toBe(res);
    expect(res.error.status).toBe(502);
    expect(classifyWrite(res.error).kind).toBe('UNCONFIRMED');
    const own = { error: { code: '23505', message: 'dup', status: 409 }, status: 409 };
    expect(withStatus(own).error.status).toBe(409);
    expect(withStatus({ data: [], error: null, status: 201 }).error).toBeNull();
    expect(withStatus({ error: { message: 'x' }, status: 0 }).error.status).toBeUndefined();
  });

  it('through postgrest-js itself: an empty-body or HTML 502/520/408 on .rpc / .from is UNCONFIRMED', async () => {
    const { PostgrestClient } = await import('@supabase/postgrest-js');
    for (const [status, body] of [[502, ''], [520, '<html>520</html>'], [408, ''], [503, '']]) {
      const db = new PostgrestClient('https://x.supabase.co/rest/v1', { fetch: async () => new Response(body, { status }) });
      const bare = await db.rpc('process_payroll_run', {});
      expect(bare.error.status).toBeUndefined();       // supabase-js alone: no status on the error
      for (const call of [db.rpc('process_payroll_run', {}), db.from('expenses').insert({ id: 'x' })]) {
        const { error } = withStatus(await call);
        expect(error.status).toBe(status);
        expect(classifyWrite(error).kind).toBe('UNCONFIRMED');
      }
    }
  });
});
