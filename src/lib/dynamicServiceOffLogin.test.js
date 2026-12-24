import { describe, it, expect, beforeAll } from 'vitest';
import { fileURLToPath } from 'node:url';
import { build } from 'esbuild';

/**
 * supabase/functions/dynamic-service, run here with its two Deno imports
 * replaced: a login that is off or removed creates no login, whatever its
 * role. The function writes with the service role, so nothing else stops it.
 */
let handler; let caller; let writes; let seat; let refusal;
beforeAll(async () => {
  // Its own shared files are bundled in; the two Deno imports become the
  // `serve` and `createClient` handed over below.
  const out = await build({
    entryPoints: [fileURLToPath(new URL('../../supabase/functions/dynamic-service/index.ts', import.meta.url))],
    bundle: true, write: false, format: 'iife', logLevel: 'silent',
    plugins: [{ name: 'deno-imports', setup(b) {
      b.onResolve({ filter: /^https:/ }, (x) => ({ path: x.path, namespace: 'given' }));
      b.onLoad({ filter: /.*/, namespace: 'given' }, () => ({ contents: 'module.exports = given;', loader: 'js' }));
    } }],
  });
  const code = out.outputFiles[0].text;
  const createClient = () => ({
    auth: {
      getUser: async () => ({ data: { user: { id: 'u1' } }, error: null }),
      admin: {
        createUser: async (u) => { writes.push(['auth', u.email]); return { data: { user: { id: 'new' } }, error: null }; },
        deleteUser: async (id) => { writes.push(['auth removed', id]); return { error: null }; },
        updateUserById: async () => ({ error: null }),
      },
    },
    rpc: async (fn) => ({ data: fn === 'plan_seat_status' ? seat : null, error: null }),
    from: (t) => ({
      select: () => ({ eq: () => ({ single: async () => ({ data: caller, error: null }) }) }),
      upsert: async (row) => { writes.push([t, row]); return { error: refusal }; },
    }),
  });
  new Function('given', 'Deno', code)({ serve: (h) => { handler = h; }, createClient }, { env: { get: () => 'x' } });
});

const T = 'shop-1';
const call = async (who, body = {}, db = {}) => {
  seat = db.seat ?? { full: false }; refusal = db.refusal ?? null;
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

describe('dynamic-service: the off check and the plan limit together', () => {
  const FULL = { full: true, plan: 'GROWTH', users_limit: 3, users_active: 3 };
  const owner = { roles: ['OWNER'] };
  it('an off owner of a full shop is told it is off, and nothing is written', async () => {
    const r = await call({ ...owner, status: 'INACTIVE' }, {}, { seat: FULL });
    expect([r.status, r.body.error]).toEqual([403, 'This login is switched off.']);
    expect(r.writes).toEqual([]);
  });
  it('an active owner of a full shop is refused before a sign-in is made', async () => {
    const r = await call(owner, {}, { seat: FULL });
    expect([r.status, r.body.code]).toEqual([409, 'PLAN-02']);
    expect(r.writes).toEqual([]);
  });
  it('the database refuses the users row: the reason, not 200, and the sign-in is removed again', async () => {
    const r = await call(owner, {}, { refusal: { code: '23514', message: 'PLAN_USER_LIMIT: The Growth plan allows 3 logins, and this shop has 3.' } });
    expect([r.status, r.body.code]).toEqual([409, 'PLAN-02']);
    expect(r.body.error).toContain('allows 3 logins');
    expect(r.writes.map((w) => w[0])).toEqual(['auth', 'users', 'auth removed']);
  });
});
