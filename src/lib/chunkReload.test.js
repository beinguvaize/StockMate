import { readFileSync } from 'node:fs';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { reloadForMissingFile, __newPageForTests } from './chunkReload';

const store = () => { const m = new Map(); return { getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, v) }; };

describe('a missing page file reloads at most once in 30 seconds', () => {
  beforeEach(() => __newPageForTests());

  it('a file missing for good: one reload, then the error page, not a loop', () => {
    const storage = store(); const reload = vi.fn();
    let now = 1_000_000;
    const answers = [];
    for (let page = 0; page < 10; page += 1) { // each page load meets the same missing file
      __newPageForTests();
      answers.push(reloadForMissingFile({ storage, reload, now }));
      now += 2_000;
    }
    expect(reload).toHaveBeenCalledTimes(1);
    expect(answers).toEqual([true, ...Array(9).fill(false)]);
    __newPageForTests();
    expect(reloadForMissingFile({ storage, reload, now: 1_000_000 + 30_001 })).toBe(true); // the next deploy
  });

  it('main.jsx and ErrorBoundary on one page: one reload, and both know it is coming', () => {
    const storage = store(); const reload = vi.fn();
    expect([reloadForMissingFile({ storage, reload }), reloadForMissingFile({ storage, reload })]).toEqual([true, true]);
    expect(reload).toHaveBeenCalledTimes(1);
  });

  it('storage blocked: no reload, a loop could not be stopped', () => {
    const reload = vi.fn();
    expect(reloadForMissingFile({ storage: { getItem() { throw new Error('blocked'); } }, reload })).toBe(false);
    expect(reload).not.toHaveBeenCalled();
  });

  it('both places use it', () => {
    const src = (p) => readFileSync(new URL(`../${p}`, import.meta.url), 'utf8');
    expect(src('main.jsx')).toMatch(/if \(!isQuietLoadError\(e\)\) reloadForMissingFile\(\);/);
    expect(src('main.jsx')).not.toMatch(/window\.location\.reload/);
    expect(src('components/ErrorBoundary.jsx')).toMatch(/isChunkError\(error\) && reloadForMissingFile\(\)/);
  });
});
