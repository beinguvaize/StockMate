import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { holdForPayment, metOnTheWay, onPaymentOnTheWay, paymentOnTheWay } from './paymentOnTheWay';
import { classifyWrite, mayHaveCommitted } from './serverReach';

const line = (...lines) => ({ lines, suppliers: ['sup'] });
const whole = (id = 'sup') => ({ suppliers: [id] });

/** The browser's locks, as far as they are used: ifAvailable, shared and exclusive. */
const fakeLocks = () => {
  const held = [];
  return { held, request: async (name, { mode }, run) => {
    if (held.some((l) => l.name === name && (l.mode === 'exclusive' || mode === 'exclusive'))) return run(null);
    const l = { name, mode }; held.push(l);
    try { return await run(l); } finally { held.splice(held.indexOf(l), 1); }
  } };
};
let locks;
beforeEach(() => { locks = fakeLocks(); vi.stubGlobal('navigator', { locks }); });
afterEach(() => vi.unstubAllGlobals());
const tick = () => new Promise((r) => { setTimeout(r, 0); });

describe('one payment on its way for one bill', () => {
  it.each([
    ['the same line', line('A'), line('A'), true],
    ['a bill that shares one line', line('A', 'B'), line('B', 'C'), true],
    ['another bill of the supplier', line('A'), line('B'), false],
    ['the whole supplier, then a bill of theirs', whole(), line('A'), true],
    ['a bill, then its whole supplier', line('A'), whole(), true],
    ['another supplier', line('A'), whole('sup2'), false],
  ])('%s', async (_n, first, second, meets) => {
    const letGo = await holdForPayment(first);
    const other = await holdForPayment(second);
    expect(other === null).toBe(meets);
    other?.(); letGo();
    const again = await holdForPayment(second); expect(again).toBeTruthy(); again();
  });

  it('a page is not told of its own, and every page hears once that it ended', async () => {
    const page = {}; const heard = vi.fn(); const off = onPaymentOnTheWay(heard);
    const letGo = await holdForPayment({ ...line('A'), page });
    expect(paymentOnTheWay({ ...line('A'), page })).toBeUndefined();
    expect(paymentOnTheWay({ ...line('A'), page: {} })).toBeTruthy();
    letGo(); letGo(); off();
    expect(heard.mock.calls.map(([h]) => h?.lines)).toEqual([undefined, ['A']]);
  });

  it.each([['a line', line('A'), line('A'), true], ['its whole supplier', whole(), line('A'), true], ['another bill', line('A'), line('B'), false]])('another tab has %s', async (_n, there, here, meets) => {
    vi.resetModules(); const tab = await import('./paymentOnTheWay');   // its own list of holds, the same locks
    const letGo = await tab.holdForPayment(there);
    const mine = await holdForPayment(here);
    expect(mine === null).toBe(meets);
    mine?.(); letGo(); await tick();
    expect(locks.held).toEqual([]);
    const again = await holdForPayment(here); expect(again).toBeTruthy(); again();
  });

  it('no locks in the browser, or none given: this tab still holds its own', async () => {
    vi.spyOn(console, 'error').mockImplementation(() => {});
    for (const nav of [{}, { locks: { request: async () => { throw new Error('not allowed'); } } }]) {
      vi.stubGlobal('navigator', nav);
      const letGo = await holdForPayment(line('A'));
      expect(letGo).toBeTruthy(); expect(await holdForPayment(line('A'))).toBe(null); letGo();
    }
    vi.restoreAllMocks();
  });

  it('a payment that met one was not sent, and is never said to be in doubt', () => {
    const { error } = metOnTheWay();
    expect(mayHaveCommitted(error)).toBe(false);
    expect(classifyWrite(error, { noun: 'payment' })).toMatchObject({ maySaved: false, title: 'Not saved', detail: expect.stringMatching(/still on its way/) });
  });
});
