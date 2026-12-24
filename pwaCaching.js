/**
 * The Rust core's .wasm file in the service worker (vite.config.js). Kept the
 * first time a page uses it, not downloaded for every shop up front: today only
 * the demo shop's switches load it. The name carries a hash of its content, so
 * a kept copy is never out of date; a new build is a new name.
 *
 * Workbox copies urlPattern into sw.js as text: it must not use anything
 * defined outside itself.
 */
export const rustCoreFile = {
  urlPattern: ({ url, sameOrigin }) => sameOrigin && /\/assets\/bookledger_core_wasm_bg-[\w-]+\.wasm$/.test(url.pathname),
  handler: 'CacheFirst',
  options: {
    cacheName: 'rust-core',
    expiration: { maxEntries: 2 },
    // The host answers a missing file with the home page and status 200.
    cacheableResponse: { statuses: [200], headers: { 'Content-Type': 'application/wasm' } },
  },
};

/**
 * What every browser downloads up front (vite.config.js). Every script, style,
 * page, icon and font, and the pictures the signed-in app can show. Left out:
 * the marketing pages' pictures and the pictures nothing uses (no saved product
 * points at a sample picture). The files stay in public/ and load from the
 * network. src/lib/precacheList.test.js pins the list.
 */
export const precacheFiles = {
  globPatterns: ['**/*.{js,css,html,ico,png,svg,woff2}'],
  globIgnores: [
    '**/node_modules/**/*', // workbox's own default, lost if not repeated
    'landing/**/*.{png,svg,ico}',
    'screens/**/*.png',
    'images/**/*.{png,svg,ico}',
    'assets/products/**/*.{png,svg,ico}',
  ],
};
