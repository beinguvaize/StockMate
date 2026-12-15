import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';

/**
 * Sales history: the Cashier name for a bill rung up by an account from
 * another shop (a global admin working inside this one). Its name is not in
 * this shop's staff list, so it is asked of the server (get_cashier_names).
 */

const calls = [];
const rpc = vi.fn((fn, args) => new Promise((resolve) => { calls.push({ fn, args, resolve }); }));
vi.mock('../../../lib/supabase', () => ({ supabase: { rpc: (...a) => rpc(...a) } }));

globalThis.React = React;
const { useCashierNames, cashierIdOf } = await import('./cashierNames.js');

const OUTSIDER = 'aaaaaa11-0000-0000-0000-000000000000';
const STAFF = [{ id: 'staff-1', name: 'Counter One' }];
const bill = (id, over = {}) => ({ id, bookedBy: OUTSIDER, ...over });

const Probe = ({ sales, staff }) => {
  const nameOf = useCashierNames(sales, staff);
  return <p>{sales.map((s) => nameOf(s)).join('|')}</p>;
};

describe('useCashierNames', () => {
  let dom; let root; let act;
  const rawText = (n) => (n.nodeType === 3 ? n.nodeValue : (n.childNodes || []).map(rawText).join(''));
  const shown = () => rawText(dom.container).trim();
  const render = async (sales, staff = STAFF) => {
    await act(async () => { root.render(<Probe sales={sales} staff={staff} />); });
  };
  const answer = async (i, res) => { await act(async () => { calls[i].resolve(res); }); };

  beforeEach(async () => {
    calls.length = 0;
    rpc.mockClear();
    dom = installMiniDom();
    ({ act } = await import('react'));
    const { createRoot } = await import('react-dom/client');
    root = createRoot(dom.container);
  });
  afterEach(async () => {
    await act(async () => root.unmount());
    dom.cleanup();
    vi.restoreAllMocks();
  });

  it('the first answer is shown even though the list refreshed while it was on its way', async () => {
    await render([bill('s1')]);
    await render([bill('s1')]); // a new sales array, same bills
    await answer(0, { data: [{ id: OUTSIDER, name: 'Visiting Admin', email: null }], error: null });
    expect(shown()).toBe('Visiting Admin');
  }, 15000);

  it('a name answered while the list refreshed is still shown, and asked once', async () => {
    await render([bill('s1')]);
    expect(calls).toHaveLength(1);
    expect(calls[0].fn).toBe('get_cashier_names');
    expect(calls[0].args).toEqual({ user_ids: [OUTSIDER] });
    // The local-first store hands a new sales array (same bills) before the answer.
    await render([bill('s1')]);
    await render([bill('s1'), bill('s2')]);
    expect(calls).toHaveLength(1);
    await answer(0, { data: [{ id: OUTSIDER, name: 'Visiting Admin', email: 'x@example.test' }], error: null });
    expect(shown()).toBe('Visiting Admin|Visiting Admin');
  }, 15000);

  it('an id the server has no row for is not asked again on every refresh', async () => {
    await render([bill('s1')]);
    await answer(0, { data: [], error: null });
    await render([bill('s1')]);
    await render([bill('s1'), bill('s2')]);
    expect(calls).toHaveLength(1);
    // Last resort stays the short code.
    expect(shown()).toBe(`${OUTSIDER.slice(0, 6)}|${OUTSIDER.slice(0, 6)}`);
  }, 15000);

  it('a failed lookup is logged with the real error, never thrown, and retried on a later refresh', async () => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    await render([bill('s1')]);
    const err = { message: 'permission denied for function get_cashier_names', code: '42501' };
    await answer(0, { data: null, error: err });
    expect(warn).toHaveBeenCalledTimes(1);
    expect(warn.mock.calls[0].join(' ')).toContain('permission denied for function get_cashier_names');
    expect(shown()).toBe(OUTSIDER.slice(0, 6));
    await render([bill('s1')]);
    expect(calls).toHaveLength(2);
    await answer(1, { data: [{ id: OUTSIDER, name: 'Visiting Admin', email: null }], error: null });
    expect(shown()).toBe('Visiting Admin');
  }, 15000);

  it('a rejected request (no response at all) is logged, not thrown', async () => {
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    rpc.mockImplementationOnce(() => Promise.reject(new TypeError('Failed to fetch')));
    await render([bill('s1')]);
    await act(async () => { await Promise.resolve(); });
    expect(warn).toHaveBeenCalledTimes(1);
    expect(warn.mock.calls[0].join(' ')).toContain('Failed to fetch');
    expect(shown()).toBe(OUTSIDER.slice(0, 6));
  }, 15000);

  it('staff names need no request; the id rule is the same for lookup and label', async () => {
    await render([{ id: 's1', bookedBy: 'staff-1' }, { id: 's2', salesRepId: 'staff-1' }]);
    expect(calls).toHaveLength(0);
    expect(shown()).toBe('Counter One|Counter One');
    expect(cashierIdOf({ bookedBy: 'a', salesRepId: 'b', user_id: 'c' })).toBe('a');
    expect(cashierIdOf({ salesRepId: 'b', user_id: 'c' })).toBe('b');
    expect(cashierIdOf({ user_id: 'c' })).toBe('c');
    expect(cashierIdOf({})).toBe(null);
  }, 15000);

  it('a bill with only user_id is looked up too', async () => {
    await render([{ id: 's1', user_id: OUTSIDER }]);
    expect(calls).toHaveLength(1);
    expect(calls[0].args).toEqual({ user_ids: [OUTSIDER] });
  }, 15000);

  it('an answer after the list is closed is dropped quietly', async () => {
    const err = vi.spyOn(console, 'error').mockImplementation(() => {});
    await render([bill('s1')]);
    await act(async () => root.unmount());
    calls[0].resolve({ data: [{ id: OUTSIDER, name: 'Visiting Admin' }], error: null });
    await Promise.resolve();
    expect(err).not.toHaveBeenCalled();
    root = (await import('react-dom/client')).createRoot(dom.container);
  }, 15000);
});
