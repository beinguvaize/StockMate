import { afterEach, describe, expect, it, vi } from 'vitest';

vi.mock('./supabase', () => ({ probeConnectivity: async (_ms, get) => { try { return (await get('health', {})).ok; } catch { return false; } } }));
const { couldNotLeave, noNetwork } = await import('./purchaseGstAnswers');

afterEach(() => vi.unstubAllGlobals());

describe('a request that could not leave', () => {
  it.each([
    [new TypeError('Failed to fetch'), true],                                    // Chrome
    [{ message: 'TypeError: Failed to fetch' }, true],                           // as the client hands it on
    [new TypeError('Load failed'), true],                                        // Safari
    [new TypeError('NetworkError when attempting to fetch resource.'), true],    // Firefox
    [new Error('supabase request timed out'), false],
    [{ message: 'TimeoutError: supabase request timed out' }, false],
    [new DOMException('signal is aborted without reason', 'AbortError'), false],
    [new Error('refresh timeout'), false],
    [{ code: '42501', message: 'permission denied' }, false],
    [null, false],
  ])('%o: %s', (err, yes) => { expect(couldNotLeave(err)).toBe(yes); });
});

describe('no network: one short try decides', () => {
  const answers = { ok: async () => ({ ok: true, status: 200 }), busy: async () => ({ ok: false, status: 503 }),
    none: async () => { throw new TypeError('Failed to fetch'); }, slow: async () => { throw new DOMException('aborted', 'AbortError'); } };
  it.each([
    ['ok', true, false], ['busy', true, false], ['slow', true, false], ['none', true, true],
    ['ok', false, false], ['busy', false, false], ['slow', false, true], ['none', false, true],
  ])('the server: %s, the browser says online %s: %s', async (now, onLine, none) => {
    vi.stubGlobal('fetch', answers[now]); vi.stubGlobal('navigator', { onLine });
    expect(await noNetwork()).toBe(none);
  });
  it('asked by three at once, tried once; asked later, tried again', async () => {
    const get = vi.fn(answers.none); vi.stubGlobal('fetch', get); vi.stubGlobal('navigator', { onLine: true });
    expect(await Promise.all([noNetwork(), noNetwork(), noNetwork()])).toEqual([true, true, true]);
    expect(get).toHaveBeenCalledTimes(1);
    await noNetwork();
    expect(get).toHaveBeenCalledTimes(2);
  });
});
