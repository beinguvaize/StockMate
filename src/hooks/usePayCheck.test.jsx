import React from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { installMiniDom } from '../test/miniDom';

/** Without act(): a browser runs effects a moment after it has drawn, and an answer can come in between. */
globalThis.React = React;
const server = vi.hoisted(() => ({ paid: { A: 100, B: 0 } }));
vi.mock('../lib/supabase', () => ({ supabase: { from: () => ({ select: () => ({
  eq: () => ({ maybeSingle: async () => ({ data: null, error: null }) }),
  in: async (_c, ids) => ({ data: ids.map((id) => ({ id, paid_amount: server.paid[id] })), error: null }),
}) }) } }));
const { usePayCheck } = await import('./usePayCheck');
const wait = () => new Promise((r) => { setTimeout(r, 30); });
const until = async (test) => { for (let i = 0; i < 50 && !test(); i += 1) await wait(); expect(test()).toBeTruthy(); };
let dom; let root;
beforeEach(() => { dom = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = false; vi.spyOn(console, 'error').mockImplementation(() => {}); });
afterEach(async () => { root.unmount(); await wait(); dom.cleanup(); vi.restoreAllMocks(); });

it('a payment on B that is refused between the drawing of A\'s good read and its effect: B stays held', async () => {
  const no = { error: { code: 'P0001', message: 'no' } };
  let refuseB; let show; let hook; let drawn = false;
  const Page = () => {
    const [paid, setPaid] = React.useState(0);
    show = setPaid;
    const purchases = React.useMemo(() => [{ id: 'A', paid_amount: paid }, { id: 'B', paid_amount: 0 }], [paid]);
    hook = usePayCheck({ tenantId: 't1', purchases, bills: [], refetch() {}, notify() {}, onRead() {}, payPurchase: (p) => (p.purchaseId === 'A' ? Promise.resolve(no) : new Promise((r) => { refuseB = () => r(no); })) });
    React.useLayoutEffect(() => { if (paid === 100) { drawn = true; refuseB(); } }, [paid]);
    return null;
  };
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  root.render(<Page />);
  await until(() => hook);
  await hook.payLine({ purchaseId: 'A', amount: 10 });
  hook.payLine({ purchaseId: 'B', amount: 10 });
  await hook.checkPaid();
  await wait();
  expect(hook.isHeld([{ id: 'A' }])).toBe(true);   // the list is still old
  show(100);
  await until(() => drawn); await wait();
  expect(hook.isHeld([{ id: 'B' }])).toBe(true);
  await hook.checkPaid(); await wait();
  expect(hook.isHeld([{ id: 'A' }, { id: 'B' }])).toBe(false);
});
