/**
 * Mac: tell the shop a newer version is out, and hand them the installer.
 * ==========================================================================
 *
 * The Mac build is not signed (no Apple certificate), and electron-updater
 * can only install a signed app on macOS -- and only from a .zip, which the
 * release does not carry. So on a Mac it used to check, find the newer
 * version, try to download it and stop with "ZIP file not provided", shown
 * as "Update check failed". Nothing was ever installed.
 *
 * What works unsigned: on open, read the latest PUBLISHED release from
 * GitHub (drafts and pre-releases are never returned by /releases/latest),
 * and when it is newer, offer the .dmg for this Mac's chip. The shop drags
 * the new app into Applications as they did the first time.
 *
 * Windows is not touched: it keeps electron-updater (main.cjs).
 *
 * Where releases are is written once, in package.json (build.publish). The
 * build puts it into the app as app-update.yml; Windows reads that file, and
 * so does this.
 *
 * Kept free of `electron` so it can be tested on its own.
 */

const fs = require('fs');
const path = require('path');

/** 'owner/repo' from the app's own app-update.yml; null (and logged) when it cannot be read. */
function readRepo(resourcesPath) {
  try {
    const text = fs.readFileSync(path.join(resourcesPath, 'app-update.yml'), 'utf8');
    const value = (key) => {
      const m = new RegExp(`^${key}:[ \\t]*['"]?([\\w.-]+)['"]?[ \\t]*\\r?$`, 'm').exec(text);
      if (!m) throw new Error(`app-update.yml: no usable ${key}`);
      return m[1];
    };
    return `${value('owner')}/${value('repo')}`;
  } catch (e) {
    console.error('[update] no release address in this app:', e);
    return null;
  }
}

/** [major, minor, patch] from '1.6.38' or 'v1.6.38'; null when it is not one. */
function parseVersion(v) {
  const m = /^v?(\d+)\.(\d+)\.(\d+)(?:[-+].*)?$/.exec(String(v == null ? '' : v).trim());
  return m ? [Number(m[1]), Number(m[2]), Number(m[3])] : null;
}

/** true when `latest` is a higher version than `current`. */
function isNewer(latest, current) {
  const a = parseVersion(latest);
  const b = parseVersion(current);
  if (!a || !b) return false;
  for (let i = 0; i < 3; i += 1) {
    if (a[i] !== b[i]) return a[i] > b[i];
  }
  return false;
}

/** The check for one repo ('owner/repo'); with null it can tell nothing and opens nothing. */
function forRepo(repo) {
  const LATEST_URL = `https://api.github.com/repos/${repo}/releases/latest`;
  const RELEASES_PAGE = `https://github.com/${repo}/releases/latest`;

  /**
   * The .dmg for this chip ('arm64' | 'x64'), from the release's assets.
   *   StockMate-<v>-arm64.dmg / StockMate-<v>-x64.dmg   one per chip
   *   StockMate-<v>-universal.dmg                       either chip
   *   StockMate-<v>.dmg (no chip in the name)           the release built until
   *                                                     now, on an Apple-chip
   *                                                     runner: arm64 only
   * null when there is none for this chip (an Intel Mac and an arm64-only
   * release): the caller then sends the shop to the release page instead of a
   * file that will not open.
   */
  function pickDmg(assets, arch) {
    const dmgs = (Array.isArray(assets) ? assets : [])
      .filter((a) => a && typeof a.name === 'string' && /\.dmg$/i.test(a.name)
        && typeof a.browser_download_url === 'string'
        && a.browser_download_url.startsWith(`https://github.com/${repo}/releases/download/`));
    const byChip = (chip) => dmgs.find((a) => new RegExp(`[-_.]${chip}\\.dmg$`, 'i').test(a.name));
    const own = byChip(arch === 'x64' ? 'x64' : 'arm64');
    if (own) return own.browser_download_url;
    const universal = byChip('universal');
    if (universal) return universal.browser_download_url;
    if (arch !== 'x64') {
      const plain = dmgs.find((a) => !/[-_.](arm64|x64|universal)\.dmg$/i.test(a.name));
      if (plain) return plain.browser_download_url;
    }
    return null;
  }

  /**
   * Ask GitHub for the latest published release.
   *   { state: 'mac-available', version, url, file }  newer; url is the .dmg
   *                                                    (file true) or the
   *                                                    release page (file false)
   *   { state: 'none' }                                this is the latest
   *   null                                             could not tell (offline,
   *                                                    GitHub down, rate limit,
   *                                                    odd answer): say nothing
   * Never throws.
   */
  async function checkMacRelease({ fetchImpl, currentVersion, arch, timeoutMs = 10000 }) {
    if (!repo) return null;
    try {
      const ctrl = typeof AbortController === 'function' ? new AbortController() : null;
      const timer = ctrl ? setTimeout(() => ctrl.abort(), timeoutMs) : null;
      let res;
      try {
        res = await fetchImpl(LATEST_URL, {
          headers: { Accept: 'application/vnd.github+json', 'User-Agent': 'StockMate-desktop' },
          ...(ctrl ? { signal: ctrl.signal } : {}),
        });
      } finally {
        if (timer) clearTimeout(timer);
      }
      if (!res || !res.ok) return null;
      const rel = await res.json();
      if (!rel || rel.draft || rel.prerelease) return null;
      const version = String(rel.tag_name || '').replace(/^v/, '');
      if (!parseVersion(version)) return null;
      if (!isNewer(version, currentVersion)) return { state: 'none' };
      const dmg = pickDmg(rel.assets, arch);
      return { state: 'mac-available', version, url: dmg || RELEASES_PAGE, file: !!dmg };
    } catch {
      return null;
    }
  }

  /** Only these may be opened from the notice. */
  function isAllowedDownload(url) {
    if (!repo) return false;
    const u = String(url || '');
    return u === RELEASES_PAGE || u.startsWith(`https://github.com/${repo}/releases/download/`);
  }

  return { pickDmg, checkMacRelease, isAllowedDownload, LATEST_URL, RELEASES_PAGE };
}

module.exports = { parseVersion, isNewer, readRepo, forRepo };
