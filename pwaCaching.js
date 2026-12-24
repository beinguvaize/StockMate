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
