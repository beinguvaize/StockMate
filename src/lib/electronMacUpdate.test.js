import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { describe, it, expect, vi } from 'vitest';
import mac from '../../electron/macUpdate.cjs';

const { publish } = JSON.parse(fs.readFileSync(new URL('../../package.json', import.meta.url), 'utf8')).build;
const REPO = 'beinguvaize/bookledger-releases';
const { parseVersion, isNewer, readRepo, forRepo } = mac;
const { pickDmg, checkMacRelease, isAllowedDownload, RELEASES_PAGE } = forRepo(REPO);

const DL = `https://github.com/${REPO}/releases/download`;
const asset = (name, tag = 'v1.6.39') => ({ name, browser_download_url: `${DL}/${tag}/${name}` });

describe('where updates come from: one address, in package.json', () => {
  const install = (text) => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'mac-update-'));
    if (text != null) fs.writeFileSync(path.join(dir, 'app-update.yml'), text);
    return dir;
  };
  it('the releases repo', () => {
    expect(publish).toMatchObject({ provider: 'github', owner: 'beinguvaize', repo: 'bookledger-releases' });
  });
  it('no repo name is written in the desktop code', () => {
    for (const f of ['main.cjs', 'macUpdate.cjs', 'preload.cjs']) {
      expect(fs.readFileSync(new URL(`../../electron/${f}`, import.meta.url), 'utf8')).not.toMatch(/beinguvaize/);
    }
  });
  it('a Mac reads it from the file the build puts in the app, as Windows does', () => {
    expect(readRepo(install('owner: beinguvaize\nrepo: some-test-repo\nprovider: github\nreleaseType: release\nupdaterCacheDirName: x\n'))).toBe('beinguvaize/some-test-repo');
    expect(readRepo(install("provider: github\r\nowner: 'a-b'\r\nrepo: \"c.d\"\r\n"))).toBe('a-b/c.d');
  });
  it('no file, or an odd one: no address, and the check says it could not tell', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    for (const text of [null, '', 'owner: a\n', 'owner: a\nrepo: ../b\n']) expect(readRepo(install(text))).toBeNull();
    expect(console.error).toHaveBeenCalledTimes(4);
    const fetchImpl = vi.fn();
    const none = forRepo(null);
    await expect(none.checkMacRelease({ fetchImpl, currentVersion: '1.6.38', arch: 'arm64' })).resolves.toBeNull();
    expect(fetchImpl).not.toHaveBeenCalled();
    expect(none.isAllowedDownload('https://github.com/null/releases/latest')).toBe(false);
    vi.restoreAllMocks();
  });
  it('another address: only its own files', () => {
    const other = forRepo('beinguvaize/some-test-repo');
    expect(other.isAllowedDownload(`${DL}/v1.6.39/x.dmg`)).toBe(false);
    expect(other.isAllowedDownload('https://github.com/beinguvaize/some-test-repo/releases/download/v1.6.39/x.dmg')).toBe(true);
  });
});

describe('versions', () => {
  it('reads 1.6.38 and v1.6.38', () => {
    expect(parseVersion('v1.6.38')).toEqual([1, 6, 38]);
    expect(parseVersion('1.6.38')).toEqual([1, 6, 38]);
    expect(parseVersion('mobile-v1.7.46')).toBeNull();
    expect(parseVersion('')).toBeNull();
  });
  it('newer only when higher, by number not by text', () => {
    expect(isNewer('1.6.39', '1.6.38')).toBe(true);
    expect(isNewer('1.6.100', '1.6.99')).toBe(true);
    expect(isNewer('1.7.0', '1.6.38')).toBe(true);
    expect(isNewer('1.6.38', '1.6.38')).toBe(false);
    expect(isNewer('1.6.37', '1.6.38')).toBe(false);
    expect(isNewer('junk', '1.6.38')).toBe(false);
  });
});

describe('the .dmg for this chip', () => {
  const perChip = [asset('StockMate-1.6.39-arm64.dmg'), asset('StockMate-1.6.39-x64.dmg'), asset('StockMate-Setup-1.6.39.exe'), asset('StockMate-1.6.39-arm64.dmg.blockmap')];
  it('one per chip: each Mac gets its own', () => {
    expect(pickDmg(perChip, 'arm64')).toBe(`${DL}/v1.6.39/StockMate-1.6.39-arm64.dmg`);
    expect(pickDmg(perChip, 'x64')).toBe(`${DL}/v1.6.39/StockMate-1.6.39-x64.dmg`);
  });
  it('a release from before (one dmg, built on an Apple chip): Apple Macs only', () => {
    const old = [asset('StockMate-1.6.36.dmg', 'v1.6.36'), asset('StockMate-Setup-1.6.36.exe', 'v1.6.36')];
    expect(pickDmg(old, 'arm64')).toBe(`${DL}/v1.6.36/StockMate-1.6.36.dmg`);
    expect(pickDmg(old, 'x64')).toBeNull();
  });
  it('universal fits either; nothing from another site', () => {
    expect(pickDmg([asset('StockMate-1.6.39-universal.dmg')], 'x64')).toMatch(/universal\.dmg$/);
    expect(pickDmg([{ name: 'StockMate-1.6.39-arm64.dmg', browser_download_url: 'https://evil.example/x.dmg' }], 'arm64')).toBeNull();
  });
});

const reply = (body, ok = true) => vi.fn().mockResolvedValue({ ok, json: async () => body });

describe('checkMacRelease', () => {
  const rel = { tag_name: 'v1.6.39', draft: false, prerelease: false, assets: [asset('StockMate-1.6.39-arm64.dmg'), asset('StockMate-1.6.39-x64.dmg')] };

  it('newer: "available" with the dmg for this chip', async () => {
    const fetchImpl = reply(rel);
    await expect(checkMacRelease({ fetchImpl, currentVersion: '1.6.38', arch: 'x64' }))
      .resolves.toEqual({ state: 'mac-available', version: '1.6.39', url: `${DL}/v1.6.39/StockMate-1.6.39-x64.dmg`, file: true });
    expect(fetchImpl.mock.calls[0][0]).toBe(`https://api.github.com/repos/${REPO}/releases/latest`);
  });
  it('newer but no file for this chip: the release page', async () => {
    const r = await checkMacRelease({ fetchImpl: reply({ ...rel, assets: [asset('StockMate-1.6.39.dmg')] }), currentVersion: '1.6.38', arch: 'x64' });
    expect(r).toEqual({ state: 'mac-available', version: '1.6.39', url: RELEASES_PAGE, file: false });
  });
  it('same or older: none', async () => {
    await expect(checkMacRelease({ fetchImpl: reply(rel), currentVersion: '1.6.39', arch: 'arm64' })).resolves.toEqual({ state: 'none' });
  });
  it('offline, an error answer, a draft or a pre-release: null (say nothing), never throws', async () => {
    await expect(checkMacRelease({ fetchImpl: vi.fn().mockRejectedValue(new TypeError('fetch failed')), currentVersion: '1.6.38', arch: 'arm64' })).resolves.toBeNull();
    await expect(checkMacRelease({ fetchImpl: reply({ message: 'rate limited' }, false), currentVersion: '1.6.38', arch: 'arm64' })).resolves.toBeNull();
    await expect(checkMacRelease({ fetchImpl: reply({ ...rel, draft: true }), currentVersion: '1.6.38', arch: 'arm64' })).resolves.toBeNull();
    await expect(checkMacRelease({ fetchImpl: reply({ ...rel, prerelease: true }), currentVersion: '1.6.38', arch: 'arm64' })).resolves.toBeNull();
    await expect(checkMacRelease({ fetchImpl: reply({ tag_name: 'mobile-v1.7.50' }), currentVersion: '1.6.38', arch: 'arm64' })).resolves.toBeNull();
    await expect(checkMacRelease({ fetchImpl: vi.fn().mockResolvedValue({ ok: true, json: async () => { throw new Error('bad json'); } }), currentVersion: '1.6.38', arch: 'arm64' })).resolves.toBeNull();
  });
  it('a hung connection gives up (aborted) instead of waiting forever', async () => {
    const fetchImpl = vi.fn((_u, { signal }) => new Promise((_, rej) => signal.addEventListener('abort', () => rej(new Error('aborted')))));
    await expect(checkMacRelease({ fetchImpl, currentVersion: '1.6.38', arch: 'arm64', timeoutMs: 20 })).resolves.toBeNull();
  });
});

describe('only GitHub release URLs of this repo are opened', () => {
  it('allows the dmg and the release page, nothing else', () => {
    expect(isAllowedDownload(`${DL}/v1.6.39/StockMate-1.6.39-x64.dmg`)).toBe(true);
    expect(isAllowedDownload(RELEASES_PAGE)).toBe(true);
    expect(isAllowedDownload('https://github.com/someone/else/releases/download/x.dmg')).toBe(false);
    expect(isAllowedDownload('file:///etc/passwd')).toBe(false);
  });
});

describe('main process wiring (source shape)', () => {
  it('Mac never calls electron-updater; Windows still does', () => {
    const src = fs.readFileSync(new URL('../../electron/main.cjs', import.meta.url), 'utf8');
    expect(src).toMatch(/if \(isMac\) \{ checkMac\(manual\); return; \}\s*autoUpdater\.checkForUpdates\(\)/);
    expect(src).toMatch(/ipcMain\.handle\('update:install', \(\) => \{ if \(!isMac\) autoUpdater\.quitAndInstall\(\); \}\)/);
    // Quiet on open: only a check the shop asked for reports a failure.
    expect(src).toMatch(/if \(!manual\) return;/);
  });
});
