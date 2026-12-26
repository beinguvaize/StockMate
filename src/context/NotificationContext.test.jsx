import React, { act } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';

globalThis.React = React;
let dom; let root; let api;
beforeEach(async () => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  const { createRoot } = await import('react-dom/client');
  const { NotificationProvider, useNotifications } = await import('./NotificationContext');
  const Use = () => { api = useNotifications(); return null; };
  root = createRoot(dom.container);
  await act(async () => root.render(<NotificationProvider><Use /></NotificationProvider>));
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
});
afterEach(() => { vi.useRealTimers(); dom.cleanup(); });

it('a notice goes after its time, one that stays does not', async () => {
  act(() => { api.addNotification('five seconds'); api.addNotification('stays', 'error', 0); });
  expect(api.notifications.map((n) => n.message)).toEqual(['five seconds', 'stays']);
  act(() => { vi.advanceTimersByTime(5000); });
  expect(api.notifications.map((n) => n.message)).toEqual(['stays']);
  act(() => root.unmount());
});

it('no timer is left when the provider goes, nor started after', () => {
  act(() => { api.addNotification('one'); api.addNotification('two'); });
  act(() => root.unmount()); vi.advanceTimersByTime(0);
  const left = vi.getTimerCount();
  api.addNotification('late');
  expect([left, vi.getTimerCount()]).toEqual([0, 0]);
});
