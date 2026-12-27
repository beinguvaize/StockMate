import { readFileSync, readdirSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { quietImport, isQuietLoadError } from './quietLoad';
import { shadowBillTotals, shadowStats, DEMO_TENANT_ID, FLAG_KEY, CORE_CACHE, startCore, exactScaled, __resetShadowForTests } from './shadow';
import { runProbe, runReturnCheck, __resetProbeForTests } from './probe';
import { rustCoreFile } from '../../../pwaCaching.js';

const event = (message) => ({ payload: new Error(message) });
const chrome = (f) => event(`Failed to fetch dynamically imported module: https://app.example.in/assets/${f}`);
const never = () => new Promise(() => {});

describe('a missing file of the Rust core never reloads the page', () => {
  it('nothing of the core loading: every missing file reloads, as before', () => {
    expect(isQuietLoadError(chrome('Reports-ab12.js'))).toBe(false);
    expect(isQuietLoadError(event('Importing a module script failed.'))).toBe(false);
  });

  it('the core\'s own file does not; a page\'s file at the same moment still does', () => {
    quietImport('bookledger_core_wasm', never);
    expect(isQuietLoadError(chrome('bookledger_core_wasm-BTFH0Djz.js'))).toBe(true);
    expect(isQuietLoadError(event('error loading dynamically imported module: https://app.example.in/assets/bookledger_core_wasm-B_x.js'))).toBe(true);
    expect(isQuietLoadError(event('Importing a module script failed.'))).toBe(true); // Safari names no file
    expect(isQuietLoadError(chrome('Reports-ab12.js'))).toBe(false);
    expect(isQuietLoadError(event('Unable to preload CSS for /assets/Reports-ab12.css'))).toBe(false);
  });

  it('is told while the load runs, the failure still reaches the caller, and it is over after', async () => {
    let seen;
    const load = async () => { await null; seen = isQuietLoadError(chrome('drive-1.js')); throw new Error('gone'); };
    await expect(quietImport('drive', load)).rejects.toThrow('gone');
    expect(seen).toBe(true);
    expect(isQuietLoadError(chrome('drive-1.js'))).toBe(false);
  });

  it('every lazy file of the core is loaded that way, and main.jsx asks', () => {
    const src = fileURLToPath(new URL('../../', import.meta.url));
    const bare = [];
    for (const f of readdirSync(src, { recursive: true })) {
      if (!/\.jsx?$/.test(f) || /\.test\.jsx?$/.test(f) || f.endsWith('quietLoad.js')) continue;
      readFileSync(`${src}/${f}`, 'utf8').split('\n').forEach((l) => {
        const m = /\bimport\((['"])([^'"]+)\1\)/.exec(l.replace(/^\s*(\*|\/\/).*/, ''));
        if (m && (f.includes('lib/rustcore/') || m[2].includes('rustcore')) && !l.includes('quietImport(')) bare.push(`${f}: ${m[2]}`);
      });
    }
    expect(bare).toEqual([]);
    expect(readFileSync(`${src}/main.jsx`, 'utf8')).toMatch(/vite:preloadError', \(e\) => \{ if \(!isQuietLoadError\(e\)\) reloadForMissingFile\(\); \}/);
  });
});

describe('a core that does not load', () => {
  afterEach(() => { vi.unstubAllGlobals(); vi.restoreAllMocks(); __resetShadowForTests(); });

  it('is counted once as failed, and the bill goes on', async () => {
    vi.spyOn(console, 'warn').mockImplementation(() => {});
    const m = new Map([[FLAG_KEY, '1']]);
    const storage = { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, v), removeItem: (k) => m.delete(k) };
    const args = [DEMO_TENANT_ID, [{ quantity: 1, price: 10, taxRate: 0 }], { taxMode: 'NONE' }, { total: 10 }];
    const loadCore = () => Promise.reject(new Error('gone'));
    expect(await shadowBillTotals(...args, { storage, loadCore })).toEqual({ status: 'failed' });
    expect(await shadowBillTotals(...args, { storage, loadCore })).toEqual({ status: 'off' });
    expect(Object.values(shadowStats(storage).where).map((w) => w.failed)).toEqual([1]);
  });

  it('two versions of a bill waiting for the same load: one failure', async () => {
    vi.spyOn(console, 'warn').mockImplementation(() => {});
    const m = new Map([[FLAG_KEY, '1']]);
    const storage = { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, v), removeItem: (k) => m.delete(k) };
    let fail; const loading = new Promise((_, no) => { fail = no; });
    const bill = (q) => shadowBillTotals(DEMO_TENANT_ID, [{ quantity: q, price: 10, taxRate: 0 }], { taxMode: 'NONE' }, { total: 10 * q }, { storage, loadCore: () => loading });
    const both = [bill(1), bill(2)];
    fail(new Error('gone'));
    expect(await Promise.all(both)).toEqual([{ status: 'failed' }, { status: 'off' }]);
    expect(Object.values(shadowStats(storage).where).map((w) => w.failed)).toEqual([1]);
  });

  it('a missing print check or return check is counted once each', async () => {
    const m = new Map([[FLAG_KEY, '1']]);
    vi.stubGlobal('localStorage', { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, v), removeItem: (k) => m.delete(k) });
    __resetProbeForTests();
    const gone = () => Promise.reject(new Error('gone'));
    const print = () => runProbe('receipt', DEMO_TENANT_ID, () => ({}), null, gone);
    const back = () => runReturnCheck(DEMO_TENANT_ID, {}, [], 'NONE', {}, gone);
    expect(await Promise.all([print(), print(), back()])).toEqual([{ status: 'failed' }, { status: 'off' }, { status: 'failed' }]);
    expect([await print(), await back()]).toEqual([{ status: 'off' }, { status: 'off' }]);
    const { where } = shadowStats();
    expect([where.receipt.failed, where.return.failed]).toEqual([1, 1]);
    __resetProbeForTests();
  });

  it('a kept .wasm that does not start is thrown away; one that starts is kept', async () => {
    const del = vi.fn(async () => true);
    vi.stubGlobal('caches', { delete: del });
    const good = { default: async () => {} };
    expect(await startCore(good)).toBe(good);
    expect(del).not.toHaveBeenCalled();
    await expect(startCore({ default: async () => { throw new Error('expected magic word'); } })).rejects.toThrow('magic');
    await Promise.resolve();
    expect(del).toHaveBeenCalledWith(CORE_CACHE);
    expect(CORE_CACHE).toBe(rustCoreFile.options.cacheName);
  });

  it('only a real .wasm answer is kept: the home page with status 200 is not', () => {
    expect(rustCoreFile.options.cacheableResponse).toEqual({ statuses: [200], headers: { 'Content-Type': 'application/wasm' } });
  });
});

describe('exactScaled: a number the core cannot hold exactly is refused, never rounded', () => {
  it('reads the text the server is sent', () => {
    expect([0.335, 12, '1.25', 0, -0.5, 1.005].map((v) => exactScaled(v, 1000))).toEqual([335, 12000, 1250, 0, -500, 1005]);
    expect([0.1 + 0.2, 1.0000000001, 0.0005, 1e-7, 1e21, NaN, 'x', Infinity].map((v) => exactScaled(v, 1000))).toEqual(Array(8).fill(null));
    expect([0.123456, 0.1234567].map((v) => exactScaled(v, 1e6))).toEqual([123456, null]);
  });
});
