import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../../../test/miniDom.js';

/**
 * Older dues collected at the till carry the shop's day (Asia/Kolkata), as on
 * every other payment screen. The UTC day is the day before until 05:30.
 */
globalThis.React = React;
const { default: OutstandingPromptModal } = await import('./OutstandingPromptModal.jsx');

let dom; let root; let act; let record;
beforeEach(async () => {
  vi.useFakeTimers();
  dom = installMiniDom();
  ({ act } = await import('react'));
  record = vi.fn(async () => ({ success: false, error: 'stop here' }));
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.useRealTimers(); });

const buttons = (n, out = []) => { if (n.nodeName === 'BUTTON') out.push(n); for (const c of n.childNodes || []) buttons(c, out); return out; };
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const openAt = async (iso, onClose = () => {}) => {
  vi.setSystemTime(new Date(iso));
  await act(async () => { root.render(<OutstandingPromptModal clientId="c1" clientName="Kaveri Caterers" outstanding={500} excess={0} paymentMethod="CASH" currency="₹" onRecordPayment={record} onClose={onClose} />); });
};
const collect = () => act(async () => { await props(buttons(dom.document.body).find((b) => b.textContent.trim().startsWith('Collect ₹'))).onClick({ preventDefault() {}, stopPropagation() {} }); });
const datedOn = () => record.mock.calls.at(-1)[2];

describe('POS older dues: closed a moment after it is recorded', () => {
  it.each([[false, 1], [true, 0]])('taken off the screen before that: %s', async (gone, times) => {
    const onClose = vi.fn();
    record.mockResolvedValue({ success: true });
    await openAt('2026-12-10T12:00:00+05:30', onClose);
    await collect();
    expect(onClose).not.toHaveBeenCalled();
    if (gone) await act(async () => root.render(null));
    await act(async () => { vi.advanceTimersByTime(750); });
    expect(onClose).toHaveBeenCalledTimes(times);
  });
});

describe('POS older dues: the day on the payment', () => {
  it('the tests run on the shop clock', () => { expect(process.env.TZ).toBe('Asia/Kolkata'); });

  it('02:00 in India is that day, not the day before', async () => {
    await openAt('2026-12-10T02:00:00+05:30');
    await collect();
    expect(datedOn()).toBe('2026-12-10');
  });

  it('23:30 in India is still that day', async () => {
    await openAt('2026-12-10T23:30:00+05:30');
    await collect();
    expect(datedOn()).toBe('2026-12-10');
  });

  it('opened before midnight, collected after: the day it was collected', async () => {
    await openAt('2026-12-10T23:59:00+05:30');
    vi.setSystemTime(new Date('2026-12-11T00:01:00+05:30'));
    await collect();
    expect(datedOn()).toBe('2026-12-11');
  });
});
