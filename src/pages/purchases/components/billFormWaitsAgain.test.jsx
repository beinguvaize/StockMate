/**
 * The wait screen of New purchase and Edit bill says that it opens as soon as the server
 * answers. A read that is cut off does not come back, so the screen asks again by itself.
 */
import React from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../../test/miniDom';

vi.mock('../../../lib/supabase', () => ({ probeConnectivity: async () => true }));

const { default: BillFormWaits } = await import('./BillFormWaits.jsx');
const { act } = React;
const CUT = 30000;   // the client cuts a read off after this long

let dom, root, read, askGst, start, fast, gst;
const shop = { id: 'b1', prices_include_gst: false };
const text = () => dom.container.textContent;
// in small steps: React draws, and asks, at the end of each act
const after = async (ms) => { for (let t = 0; t < ms; t += 500) await act(async () => { await vi.advanceTimersByTimeAsync(500); }); };
const draw = () => act(async () => root.render(
  <BillFormWaits taxColumns={gst} billGst={gst} tenantId="t1" business={{ id: 'b1', prices_include_gst: true }}
    askGst={askGst} readProfile={read} title="New Purchase" onCancel={() => {}}>
    {(known) => <p>form {String(known.business.prices_include_gst)}</p>}
  </BillFormWaits>,
));
const propsOf = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const button = (el = dom.container) => {
  if (el.nodeName === 'BUTTON' && el.textContent === 'Try again') return propsOf(el);
  for (const c of el.childNodes || []) { const b = button(c); if (b) return b; }
  return null;
};

beforeEach(async () => {
  dom = installMiniDom();
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  vi.useFakeTimers();
  vi.spyOn(console, 'error').mockImplementation(() => {});
  start = Date.now(); fast = Infinity; gst = true;
  read = vi.fn(() => (Date.now() - start >= fast ? Promise.resolve(shop)
    : new Promise((_, no) => { setTimeout(() => no(new Error('supabase request timed out')), CUT); })));
  askGst = vi.fn();
  root = (await import('react-dom/client')).createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); vi.useRealTimers(); vi.restoreAllMocks(); dom.cleanup(); });

it('the server is fast again at 40 s: the form opens by itself, on the shop\'s own setting', async () => {
  fast = 40000;
  await draw(); await after(69000);
  expect(text()).toContain('This page opens as soon as it does');
  await after(2000);
  expect(text()).toBe('form false');
});

it('asks calmly, never beside its own earlier read, and stops with the page', async () => {
  let open = 0; let most = 0;
  const slow = read.getMockImplementation();
  read.mockImplementation(() => { open += 1; most = Math.max(most, open); return slow().finally(() => { open -= 1; }); });
  await draw(); await after(174000);
  expect([read.mock.calls.length, most]).toEqual([5, 1]);
  await act(async () => root.render(null)); await after(200000);
  expect(read).toHaveBeenCalledTimes(5);
});

it('Try again asks at once, and the next turn is counted from there', async () => {
  await draw(); await after(32000);
  await act(async () => button().onClick());
  expect(read).toHaveBeenCalledTimes(2);
  await after(34000);
  expect(read).toHaveBeenCalledTimes(2);
  await after(2000);
  expect(read).toHaveBeenCalledTimes(3);
});

it('the two GST questions are asked again too, and nothing is asked once the form is open', async () => {
  fast = 0; gst = null;
  await draw(); await after(36000);
  expect(askGst).toHaveBeenCalledTimes(2);
  expect(read).toHaveBeenCalledTimes(1);
  gst = true; await draw();
  expect(text()).toBe('form false');
  await after(200000);
  expect([askGst.mock.calls.length, read.mock.calls.length]).toEqual([2, 1]);
});
