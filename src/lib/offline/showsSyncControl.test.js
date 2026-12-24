import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { readFileSync } from 'node:fs';

/**
 * Which top-bar control a window shows (approved websync boards, 6 Dec 2026):
 * the desktop SyncControl on the desktop shell and on a web shop with
 * local-first saving switched on (the VITE_LOCAL_FIRST_TENANTS test list);
 * the web WebSyncControl in every other browser.
 */

const load = async () => { vi.resetModules(); return import('./mode.js'); };

afterEach(() => {
  vi.unstubAllEnvs();
  vi.unstubAllGlobals();
});

describe('showsSyncControl', () => {
  // Pins the listed-shops rule; 'every web shop' is pinned in mode.test.js.
  beforeEach(() => { vi.stubEnv('VITE_LOCAL_FIRST_ALL', 'off'); });
  it('an ordinary web shop: no (it gets WebSyncControl)', async () => {
    vi.stubEnv('VITE_LOCAL_FIRST_TENANTS', '');
    vi.stubGlobal('navigator', { userAgent: 'Mozilla/5.0 Chrome/131' });
    vi.stubGlobal('window', {});
    const mode = await load();
    mode.configureLocalFirst('shop-1');
    expect(mode.showsSyncControl()).toBe(false);
  });

  it('a web shop on the local-first test list: yes, the full desktop control', async () => {
    vi.stubEnv('VITE_LOCAL_FIRST_TENANTS', 'shop-1, shop-2');
    vi.stubGlobal('navigator', { userAgent: 'Mozilla/5.0 Chrome/131' });
    vi.stubGlobal('window', {});
    const mode = await load();
    mode.configureLocalFirst('shop-2');
    expect(mode.showsSyncControl()).toBe(true);
    mode.configureLocalFirst('shop-9');
    expect(mode.showsSyncControl()).toBe(false);
  });

  it('the desktop shell: always yes, as on main', async () => {
    vi.stubEnv('VITE_LOCAL_FIRST_TENANTS', '');
    // A real Electron renderer always has navigator. Node 20 (CI) has no
    // global navigator, and isElectron() answers false without one, so the
    // test sets it rather than inherit it from newer Node.
    vi.stubGlobal('navigator', { userAgent: 'Mozilla/5.0 Electron/30.0.0' });
    vi.stubGlobal('window', { electron: {} });
    const mode = await load();
    mode.configureLocalFirst('shop-1');
    expect(mode.showsSyncControl()).toBe(true);
    vi.stubGlobal('navigator', { userAgent: 'Mozilla/5.0' });   // Tauri: no Electron in the UA
    vi.stubGlobal('window', { __TAURI_INTERNALS__: {} });
    expect(mode.showsSyncControl()).toBe(true);
  });
});

describe('the top bar picks one control, and the old web pieces are gone', () => {
  const src = readFileSync(new URL('../../components/AppLayout.jsx', import.meta.url), 'utf8');
  it('both headers (the top bar and the phone-width header) choose with showsSyncControl', () => {
    expect(src.match(/showsSyncControl\(\) \? <SyncControl \/> : <WebSyncControl \/>/g)).toHaveLength(2);
  });
  it('no SyncStatus (the read pill with the round refresh button) is left', () => {
    expect(src).not.toMatch(/SyncStatus/);
  });
});
