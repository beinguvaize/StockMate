import { describe, it, expect } from 'vitest';
import { rustCoreFile } from '../../../pwaCaching.js';

/** The service worker keeps the Rust core's .wasm once it has been fetched, so the core works offline. */
const hit = (href, sameOrigin = true) => rustCoreFile.urlPattern({ url: new URL(href), sameOrigin });

describe('the Rust core file offline', () => {
  it('is kept once fetched: cache first, its own small cache', () => {
    expect(hit('https://app.example.in/assets/bookledger_core_wasm_bg-BTFH0Djz.wasm')).toBe(true);
    expect(rustCoreFile.handler).toBe('CacheFirst');
    expect(rustCoreFile.options.expiration.maxEntries).toBe(2);
    expect(rustCoreFile.options.cacheableResponse.statuses).toEqual([200]);
  });

  it('touches nothing else: no other file, no server call, no other site', () => {
    expect(hit('https://app.example.in/assets/index-abc.js')).toBe(false);
    expect(hit('https://app.example.in/assets/other-abc.wasm')).toBe(false);
    expect(hit('https://x.supabase.co/rest/v1/sales?select=bookledger_core_wasm_bg.wasm', false)).toBe(false);
    expect(hit('https://other.example/assets/bookledger_core_wasm_bg-BTFH0Djz.wasm', false)).toBe(false);
  });
});
