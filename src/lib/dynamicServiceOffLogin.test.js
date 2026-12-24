import { describe, it, expect, beforeAll } from 'vitest';
import { readFileSync } from 'node:fs';
import { transform } from 'esbuild';

/**
 * supabase/functions/dynamic-service, run here with its two Deno imports
 * replaced: a login that is off or removed creates no login, whatever its
 * role. The function writes with the service role, so nothing else stops it.
 */
let handler; let caller; let writes;
beforeAll(async () => {
  const src = readFileSync(new URL('../../supabase/functions/dynamic-service/index.ts', import.meta.url), 'utf8')
    .replace(/^import .*$/gm, '');
  const { code } = await transform(src, { loader: 'ts' });
  const createClient = () => ({
    auth: {
      getUser: async () => ({ data: { user: { id: 'u1' } }, error: null }),
      admin: { createUser: async (u) => { writes.push(['auth', u.email]); return { data: { user: { id: 'new' } }, error: null }; } },
    },
    from: (t) => ({
      select: () => ({ eq: () => ({ single: async () => ({ data: caller, error: null }) }) }),
      upsert: async (row) => { writes.push([t, row]); return { error: null }; },
    }),
  });
  new Function('serve', 'createClient', 'Deno', code)((h) => { handler = h; }, createClient, { env: { get: () => 'x' } });
});

const T = 'shop-1';
const call = async (who, body = {}) => {
  caller = who && { tenant_id: T, roles: [], permissions: {}, status: 'ACTIVE', deleted_at: null, ...who };
  writes = [];
  const res = await handler(new Request('https://x.test', {
    method: 'POST', headers: { Authorization: 'Bearer t' },
    body: JSON.stringify({ email: 'new@example.test', password: 'not-a-real-one', name: 'New', roles: ['STAFF'], ...body }),
  }));
  return { status: res.status, body: await res.json(), writes };
};

const ROLES = [
  ['owner', { roles: ['OWNER'] }],
  ['platform admin', { roles: ['GLOBAL_ADMIN'] }],
  ['staff with Users edit', { roles: ['STAFF'], permissions: { users: { edit: true } } }],
];
const OFF = [
  ['switched off', { status: 'INACTIVE' }],
  ['switched off, odd spelling', { status: ' inactive ' }],
  ['removed', { deleted_at: '2026-12-01T00:00:00Z' }],
];

describe('dynamic-service: who may create a login', () => {
  for (const [role, who] of ROLES) {
    for (const [how, off] of OFF) {
      it(`${role}, ${how}: refused, nothing written`, async () => {
        const r = await call({ ...who, ...off }, { roles: ['OWNER'], tenant_id: T });
        expect(r.status).toBe(403);
        expect(r.body.error).toBe('This login is switched off.');
        expect(r.writes).toEqual([]);
      });
    }
    it(`${role}, on: creates the login`, async () => {
      const r = await call(who);
      expect(r.status).toBe(200);
      expect(r.writes.map((w) => w[0])).toEqual(['auth', 'users']);
      expect(r.writes[1][1]).toMatchObject({ status: 'ACTIVE', tenant_id: T });
    });
  }

  it('an owner with no status stored counts as on, as in the database', async () => {
    expect((await call({ roles: ['OWNER'], status: null })).status).toBe(200);
  });
  it('no profile, and staff without Users edit, stay refused', async () => {
    expect((await call(null)).status).toBe(403);
    const r = await call({ roles: ['STAFF'] });
    expect(r.status).toBe(403);
    expect(r.writes).toEqual([]);
  });
});
