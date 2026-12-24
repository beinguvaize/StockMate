import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/** A van load whose answer was lost is sent again from the results screen, and says so when it had moved. */
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
vi.mock('../hooks/useDialogClose', () => ({ useDialogClose: () => {} }));

let dom; let root; let act;
beforeEach(async () => { dom = installMiniDom(); globalThis.React = React; ({ act } = await import('react')); });
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); });

const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const text = () => dom.document.body.textContent;
const press = async (words) => {
  const el = walk(dom.document.body, (n) => n.nodeName === 'BUTTON' && n.textContent.includes(words))[0];
  expect(el, words).toBeTruthy();
  await act(async () => { await el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))].onClick(); });
};

describe.each(['load', 'unload'])('van %s', (mode) => {
  it('not confirmed: Send again sends the same line, then says it had already moved', async () => {
    const { default: VanLoadBuilder } = await import('./VanLoadBuilder.jsx');
    const { createRoot } = await import('react-dom/client');
    root = createRoot(dom.container);
    const onSubmit = vi.fn()
      .mockResolvedValueOnce({ success: false, transferred: 0, errors: ['Deduct error (p1): The server did not answer.'], unconfirmed: ['p1'] })
      .mockResolvedValueOnce({ success: true, transferred: 1, errors: [], already: ['p1'] });
    await act(async () => {
      root.render(<VanLoadBuilder mode={mode} vehicle={{ name: 'Van 1' }} warehouseItems={[{ productId: 'p1', productName: 'Rice', available: 5 }]}
        fromNow={{ p1: 0 }} onSubmit={onSubmit} onClose={() => {}} />);
    });
    await press('Rice');
    await press(mode === 'load' ? 'Load vehicle' : 'Unload vehicle');
    expect(text()).toContain('Not confirmed');
    expect(text()).toContain('could not be confirmed. Send it again');
    await press('Send again');
    expect(onSubmit.mock.calls[1]).toEqual(onSubmit.mock.calls[0]);
    expect(text()).toContain('It had already moved on the first try, so it was not moved again.');
    expect(text()).toContain(`Van 1 was already ${mode}ed · 1 unit`);
    expect(text()).toContain('Nothing was moved this time.');
    expect(text()).not.toContain(`Van 1 ${mode}ed`);
  });

  it('one moved now, one had moved before: the line under the headline counts the one', async () => {
    const { default: VanLoadBuilder } = await import('./VanLoadBuilder.jsx');
    const { createRoot } = await import('react-dom/client');
    root = createRoot(dom.container);
    const onSubmit = async () => ({ success: true, transferred: 2, errors: [], already: ['p1'] });
    await act(async () => {
      root.render(<VanLoadBuilder mode={mode} vehicle={{ name: 'Van 1' }} onSubmit={onSubmit} onClose={() => {}}
        warehouseItems={[{ productId: 'p1', productName: 'Rice', available: 5 }, { productId: 'p2', productName: 'Dal', available: 5 }]} />);
    });
    await press('Rice'); await press('Dal');
    await press(mode === 'load' ? 'Load vehicle' : 'Unload vehicle');
    expect(text()).toContain(`2 units (1 already ${mode}ed before)`);
    expect(text()).toContain('1 product moved this time from');
    expect(text()).not.toContain('2 products moved');
  });
});
