import 'fake-indexeddb/auto';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * Looking a handed-over client up again after a read that hung. The real server
 * client, with the sharing of reads (lib/requestShare); only the network is played.
 */
const ASHA = { id: 'C1', tenant_id: 'T1', name: 'Asha Stores', outstanding_balance: 0 };
let dom; let asked; let hang; let find;
beforeEach(async () => {
  dom = installMiniDom();
  localStorage.setItem('sm-auth-token', JSON.stringify({ access_token: 't', refresh_token: 'r', token_type: 'bearer', expires_in: 3600, expires_at: Math.floor(Date.now() / 1000) + 86400 * 3650, user: { id: 'u1', aud: 'authenticated' } }));
  vi.stubEnv('VITE_SUPABASE_URL', 'https://fake.supabase.co'); vi.stubEnv('VITE_SUPABASE_ANON_KEY', 'anon');
  vi.spyOn(console, 'error').mockImplementation(() => {}); vi.spyOn(console, 'warn').mockImplementation(() => {});
  asked = []; hang = true;
  vi.stubGlobal('fetch', (input, init) => {
    const read = { url: String(input?.url || input), ended: false }; asked.push(read);
    if (!hang) return Promise.resolve(new Response(JSON.stringify([ASHA]), { status: 200, headers: { 'Content-Type': 'application/json' } }));
    return new Promise((_, no) => { init?.signal?.addEventListener('abort', () => { read.ended = true; no(init.signal.reason ?? new Error('aborted')); }); });
  });
  vi.resetModules();
  ({ findHandedClient: find } = await import('./lib/useHandedClient.js'));
});
afterEach(() => { vi.unstubAllGlobals(); vi.unstubAllEnvs(); vi.restoreAllMocks(); dom.cleanup(); });
const reads = () => asked.filter((r) => r.url.includes('/rest/v1/clients'));

it('the server is well again: the next try asks it anew and finds the client', async () => {
  expect(await find('C1', 'T1')).toEqual({ why: 'unread' });
  hang = false;
  expect((await find('C1', 'T1')).client).toMatchObject({ id: 'C1', name: 'Asha Stores' });
  expect(reads()).toHaveLength(2);
}, 15000);

it('a read given up on is ended, not left running', async () => {
  await find('C1', 'T1');
  expect(reads().map((r) => r.ended)).toEqual([true]);
}, 15000);
