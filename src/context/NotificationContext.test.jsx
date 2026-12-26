import React, { act } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';

globalThis.React = React;
let dom; let root; const now = {};
beforeEach(async () => {
  dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  const { createRoot } = await import('react-dom/client');
  const { NotificationProvider, useNotifications } = await import('./NotificationContext');
  const Use = () => { const got = useNotifications(); React.useEffect(() => { Object.assign(now, got); }); return null; };
  root = createRoot(dom.container);
  await act(async () => root.render(<NotificationProvider><Use /></NotificationProvider>));
  vi.useFakeTimers({ toFake: ['setTimeout', 'clearTimeout'] });
});
afterEach(() => { vi.useRealTimers(); dom.cleanup(); });

it('a notice goes after its time, one that stays does not', async () => {
  act(() => { now.addNotification('five seconds'); now.addNotification('stays', 'error', 0); });
  expect(now.notifications.map((n) => n.message)).toEqual(['five seconds', 'stays']);
  act(() => { vi.advanceTimersByTime(5000); });
  expect(now.notifications.map((n) => n.message)).toEqual(['stays']);
  act(() => root.unmount());
});

it('no timer is left when the provider goes, nor started after', () => {
  act(() => { now.addNotification('one'); now.addNotification('two'); });
  act(() => root.unmount()); vi.advanceTimersByTime(0);
  const left = vi.getTimerCount();
  now.addNotification('late');
  expect([left, vi.getTimerCount()]).toEqual([0, 0]);
});
