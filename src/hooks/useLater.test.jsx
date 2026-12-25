import React, { act } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';
import { useLater } from './useLater';

let dom; let root; let made;
const Part = () => { const pair = useLater(); React.useEffect(() => { made = pair; }, [pair]); return null; };
beforeEach(async () => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; vi.useFakeTimers();
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  await act(async () => root.render(<Part />));
});
afterEach(() => { vi.useRealTimers(); dom.cleanup(); });

it('runs once, a new call replaces the waiting one, cancel drops it', async () => {
  const [later, cancel] = made; const a = vi.fn(); const b = vi.fn();
  later(a, 100); later(b, 100); vi.advanceTimersByTime(500);
  expect([a.mock.calls.length, b.mock.calls.length]).toEqual([0, 1]);
  later(a, 100); cancel(); vi.advanceTimersByTime(500);
  expect(a).not.toHaveBeenCalled();
  await act(async () => root.unmount());
});

it('works under StrictMode, which takes the part off and puts it back at the start', async () => {
  await act(async () => root.render(<React.StrictMode key="strict"><Part /></React.StrictMode>));
  const [later] = made; const a = vi.fn();
  later(a, 100); vi.advanceTimersByTime(500);
  expect(a).toHaveBeenCalledTimes(1);
  await act(async () => root.unmount());
});

it('nothing runs after the component is gone, asked before or after', async () => {
  const [later] = made; const a = vi.fn();
  later(a, 100);
  await act(async () => root.unmount());
  later(a, 100); vi.advanceTimersByTime(500);
  expect(a).not.toHaveBeenCalled();
});
