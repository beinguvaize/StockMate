import { describe, it, expect, beforeEach, afterEach, vi } from 'vitest';
import { decideLocalFirst, allowlist, BUILT_IN_TENANTS } from './mode.js';

/**
 * Who bills from the local database, and who still reads the server.
 * ==========================================================================
 *
 * This is a rollout switch for the most consequential change in the plan: the
 * till stops asking the server what the catalogue is. Getting it wrong in the
 * permissive direction turns on local billing for shops nobody has tested it
 * at; getting it wrong in the restrictive direction silently stops the DESKTOP
 * app queueing sales at the counter, which is a lost bill that looks like
 * nothing happened.
 *
 * So the rule is a pure function and every branch of it is pinned here.
 */

const T = 'tenant-in-rollout';
const allow = new Set([T]);

describe('deciding local-first', () => {
  it('leaves the desktop app exactly as it was', () => {
    // No allowlist, no override, not a listed tenant: still on, because this
    // is the behaviour that has been shipping.
    expect(decideLocalFirst({ electron: true })).toBe(true);
    expect(decideLocalFirst({ electron: true, tenantId: 'anyone' })).toBe(true);
  });

  it('leaves a web tenant outside the rollout on the server path', () => {
    expect(decideLocalFirst({ electron: false, tenantId: 'someone-else', allow })).toBe(false);
  });

  it('turns on for a web tenant in the rollout', () => {
    expect(decideLocalFirst({ electron: false, tenantId: T, allow })).toBe(true);
  });

  it('can take a till out of the experiment on the spot, desktop included', () => {
    // The fallback is the behaviour that ran for a year, so 'off' must win
    // over everything — otherwise a shop having trouble has no way back
    // except a deploy.
    expect(decideLocalFirst({ electron: true, override: 'off' })).toBe(false);
    expect(decideLocalFirst({ electron: false, tenantId: T, allow, override: 'off' })).toBe(false);
  });

  it('can switch one machine on without a deploy', () => {
    expect(decideLocalFirst({ electron: false, tenantId: 'unlisted', override: 'on' })).toBe(true);
  });

  it('does not turn on for a web session with no tenant yet', () => {
    // Sign-in, tenant switch, a reload mid-auth: there is no tenant to check
    // against the allowlist, and guessing "yes" here would start caching
    // under whichever tenant resolves next.
    expect(decideLocalFirst({ electron: false, tenantId: null, allow })).toBe(false);
  });
});

describe('the cross-tab sync lock', () => {
  /**
   * A stand-in for navigator.locks that behaves the way the real one does for
   * the only option this code uses: with ifAvailable, a caller that cannot get
   * the lock is handed null immediately rather than queued.
   */
  const fakeLocks = () => {
    let held = false;
    return {
      request: async (_name, opts, fn) => {
        if (held && opts?.ifAvailable) return fn(null);
        held = true;
        try { return await fn({}); } finally { held = false; }
      },
    };
  };

  it('lets only one tab flush when Web Locks is available', async () => {
    // Two tabs share one IndexedDB and therefore one outbox. Without the lock
    // each runs its own loop over the same rows and pushes every op twice.
    const { withSyncLock } = await import('./syncEngine.js');
    const locks = fakeLocks();

    let flushes = 0;
    const work = async () => {
      flushes += 1;
      await new Promise((r) => setTimeout(r, 10));
      return 'done';
    };

    const [a, b] = await Promise.all([
      withSyncLock(work, locks),
      withSyncLock(work, locks),
    ]);

    expect(flushes, 'both tabs flushed the same outbox').toBe(1);
    // One tab did the work, the other was told to stand down. Which of the two
    // won the race is not defined, so assert the pair rather than the order.
    expect([a, b].filter((r) => r === 'done')).toHaveLength(1);
    expect([a, b].filter((r) => r === null)).toHaveLength(1);
  });

  it('runs the flush unchanged where Web Locks is missing', async () => {
    // Older Safari and some WebViews have no navigator.locks. The fallback is
    // the behaviour from before this change -- in-context single-flight only --
    // rather than a half-built mutex nobody can reason about. The flush must
    // still HAPPEN; a lock that is absent must not become a lock that is held.
    const { withSyncLock } = await import('./syncEngine.js');

    let flushes = 0;
    const work = async () => { flushes += 1; return 'done'; };

    expect(await withSyncLock(work, null)).toBe('done');
    expect(await withSyncLock(work, {})).toBe('done');      // object without .request
    expect(flushes).toBe(2);
  });

  it('releases the lock when the flush throws', async () => {
    // A tab that crashed mid-flush must not wedge every other tab. Web Locks
    // releases on page close by itself; this covers the ordinary throw.
    const { withSyncLock } = await import('./syncEngine.js');
    const locks = fakeLocks();

    await expect(withSyncLock(async () => { throw new Error('push failed'); }, locks))
      .rejects.toThrow('push failed');

    expect(await withSyncLock(async () => 'second', locks)).toBe('second');
  });
});

describe('web shops switched on in the code', () => {
  it('lists the demo shop and nothing else', () => {
    expect(BUILT_IN_TENANTS).toEqual(['3d666d92-f5b4-44c3-a811-270557ad2fc6']);
  });

  it('the demo shop is on in a browser; any other shop is not', () => {
    const allow = allowlist();
    expect(decideLocalFirst({ tenantId: BUILT_IN_TENANTS[0], electron: false, override: null, allow })).toBe(true);
    expect(decideLocalFirst({ tenantId: 'some-other-shop', electron: false, override: null, allow })).toBe(false);
  });

  it("one machine's 'off' still takes the demo shop out", () => {
    expect(decideLocalFirst({ tenantId: BUILT_IN_TENANTS[0], electron: false, override: 'off', allow: allowlist() })).toBe(false);
  });
});

describe('the tenant resolving after the screens below have mounted', () => {
  beforeEach(() => { vi.stubEnv('VITE_LOCAL_FIRST_ALL', 'off'); });
  afterEach(() => { vi.unstubAllEnvs(); });
  // ensureLocalFirstFor runs in TenantProvider's RENDER, so the answer is
  // right before any child renders or runs an effect; listeners (the sync
  // engine's starter) are told when it flips, on a microtask.
  const DEMO = BUILT_IN_TENANTS[0];
  let mode;
  beforeEach(async () => {
    Object.defineProperty(globalThis, 'navigator', {
      value: { userAgent: 'Mozilla/5.0 Chrome/131', onLine: true }, configurable: true, writable: true,
    });
    mode = await import('./mode.js');
    mode.resetLocalFirst();
  });
  afterEach(() => mode.resetLocalFirst());

  it('is off on the web until the shop is known, then on for the demo shop', () => {
    expect(mode.localFirstEnabled()).toBe(false);
    expect(mode.ensureLocalFirstFor(null)).toBe(false);
    expect(mode.ensureLocalFirstFor(DEMO)).toBe(true);
    expect(mode.localFirstEnabled()).toBe(true);
    expect(mode.ensureLocalFirstFor('other-shop')).toBe(false);
  });

  it('tells listeners when the answer flips, after the current task, not when it stays', async () => {
    const fn = vi.fn();
    const off = mode.onLocalFirstChange(fn);
    mode.ensureLocalFirstFor(DEMO);
    expect(fn).not.toHaveBeenCalled();              // not during the caller's render
    await Promise.resolve();
    expect(fn).toHaveBeenCalledTimes(1);
    mode.ensureLocalFirstFor(DEMO);                 // same answer: nothing
    mode.configureLocalFirst(DEMO);
    await Promise.resolve();
    expect(fn).toHaveBeenCalledTimes(1);
    mode.ensureLocalFirstFor('other-shop');         // flips off
    await Promise.resolve();
    expect(fn).toHaveBeenCalledTimes(2);
    off();
    mode.ensureLocalFirstFor(DEMO);
    await Promise.resolve();
    expect(fn).toHaveBeenCalledTimes(2);
  });

  it('localFirstFor answers for a shop without changing the configured state', () => {
    expect(mode.localFirstFor(DEMO)).toBe(true);
    expect(mode.localFirstFor('other-shop')).toBe(false);
    expect(mode.localFirstState().tenantId).toBe(null);
    expect(mode.localFirstEnabled()).toBe(false);
  });
});

describe('every web shop', () => {
  afterEach(() => { vi.unstubAllEnvs(); vi.resetModules(); });

  it('the rule: any signed-in shop is on, no shop is not, one machine can opt out', () => {
    expect(decideLocalFirst({ tenantId: 'any-shop', electron: false, override: null, allow: new Set(), all: true })).toBe(true);
    expect(decideLocalFirst({ tenantId: null, electron: false, override: null, allow: new Set(), all: true })).toBe(false);
    expect(decideLocalFirst({ tenantId: 'any-shop', electron: false, override: 'off', allow: new Set(), all: true })).toBe(false);
  });

  it('is the default in a browser', async () => {
    vi.resetModules();
    const mode = await import('./mode.js');
    expect(mode.webForAll()).toBe(true);
    if (!mode.isElectron()) expect(mode.localFirstFor('a-shop-not-on-any-list')).toBe(true);
    expect(mode.localFirstFor(null)).toBe(mode.isElectron());
  });

  it('VITE_LOCAL_FIRST_ALL=off hands the decision back to the list', async () => {
    vi.stubEnv('VITE_LOCAL_FIRST_ALL', 'off');
    vi.resetModules();
    const mode = await import('./mode.js');
    expect(mode.webForAll()).toBe(false);
    if (!mode.isElectron()) expect(mode.localFirstFor('a-shop-not-on-any-list')).toBe(false);
  });
});
