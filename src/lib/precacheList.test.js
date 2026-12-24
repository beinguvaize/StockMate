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
  // sample product pictures: an older version wrote these paths as a product's photo,
  // so a shop's saved products may still point at them
  ...['juice_cup', 'packet_cover', 'packing_sheet', 'paper_cup', 'paper_plate', 'paper_straw', 'plastic_cover']
    .map((n) => `assets/products/${n}.png`),
  ...['juice_cups', 'packing_sheets', 'paper_cups_bio', 'paper_cups_white', 'paper_plates', 'paper_straws', 'plastic_covers']
    .map((n) => `images/${n}.png`),
].sort();

const UNUSED_IMAGES = ['dashboard_showcase', 'ledger_logo', 'ledgr_final_logo', 'ledgr_logo_transparent',
  'ledgr_metallic_logo', 'van'].map((n) => `images/${n}.png`);
const leftOut = (f) => IMAGE.test(f) && (f.startsWith('landing/') || f.startsWith('screens/') || UNUSED_IMAGES.includes(f));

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
