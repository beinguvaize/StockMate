import { readFileSync, readdirSync } from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { getManifest } from 'workbox-build';
import { describe, it, expect } from 'vitest';
import { precacheFiles } from '../../pwaCaching.js';

/**
 * What every shop's browser downloads up front (the service worker precache).
 * The list of pictures is pinned: a new picture in public/ fails here until
 * somebody says whether the signed-in app needs it offline.
 */
const root = fileURLToPath(new URL('../../', import.meta.url));
const IMAGE = /\.(png|svg|ico)$/;

const precachedFromPublic = async () => {
  const { manifestEntries } = await getManifest({ globDirectory: path.join(root, 'public'), ...precacheFiles });
  return manifestEntries.map((e) => e.url).sort();
};

const allInPublic = readdirSync(path.join(root, 'public'), { recursive: true })
  .map((f) => String(f).split(path.sep).join('/'));

const KEPT = [
  // what the app itself shows
  'assets/van.png', 'logo.png', 'logo-clear.png', 'mark.png', 'ledgrpro-logo.png', 'ledgrpro-mark-white.png',
  // icons and the other brand files at the root
  'favicon-256.ico', 'favicon-256.png', 'favicon-32.png', 'favicon.png', 'vite.svg', 'logo-white.png',
  'ledgrpro-icon.png', 'ledgrpro-icon-white.png', 'ledgrpro-logo-white.png', 'ledgrpro-mark.png', 'ledgrpro-mark-amber.png',
].sort();

/**
 * Left out: the marketing pages' pictures, and the folders of pictures nothing
 * in the app names (assets/products/ and images/ held sample product pictures;
 * no saved product points at them, counted read-only on 24 Dec 2026).
 */
const leftOut = (f) => IMAGE.test(f) && ['landing/', 'screens/', 'assets/products/', 'images/'].some((d) => f.startsWith(d));

describe('the offline download', () => {
  it('holds exactly these pictures from public/', async () => {
    expect((await precachedFromPublic()).filter((f) => IMAGE.test(f))).toEqual(KEPT);
  });

  it('leaves out only the marketing pages\' pictures and pictures nothing uses', async () => {
    const got = new Set(await precachedFromPublic());
    const missing = allInPublic.filter((f) => /\.(js|css|html|ico|png|svg|woff2)$/.test(f) && !got.has(f));
    expect(missing.sort()).toEqual(allInPublic.filter(leftOut).sort());
  });

  it('still takes every script, style, page, icon and font', () => {
    expect(precacheFiles.globPatterns).toEqual(['**/*.{js,css,html,ico,png,svg,woff2}']);
    expect(precacheFiles.globIgnores.every((g) => g === '**/node_modules/**/*' || !/js|css|html|woff|wasm/.test(g))).toBe(true);
  });

  it('leaves out nothing the signed-in app names', () => {
    const src = readdirSync(path.join(root, 'src'), { recursive: true })
      .map(String)
      .filter((f) => /\.(jsx?|css)$/.test(f) && !/\.test\./.test(f))
      .map((f) => readFileSync(path.join(root, 'src', f), 'utf8'));
    const text = src.join('\n');
    // A root-relative mention ('/x.png' or `${BASE_URL}x.png`) of a left-out file.
    const named = allInPublic.filter(leftOut)
      .filter((f) => text.includes(`'/${f}`) || text.includes(`"/${f}`) || text.includes(`}${f}`));
    expect(named).toEqual([]);
  });

  it('is what the build uses', () => {
    expect(readFileSync(path.join(root, 'vite.config.js'), 'utf8')).toContain('...precacheFiles,');
  });
});
