import React, { act } from 'react';
import { describe, it, expect, vi, beforeAll, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom';

/** The after-sale slip opens the print dialog itself, once, and closes after it. */
vi.mock('../../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1' }) }));
vi.mock('../../../components/invoice/POSReceipt', () => ({ default: () => <div>slip</div> }));
vi.mock('react-dom', async (real) => ({ ...(await real()), createPortal: (node) => node }));

let root; let CashBillPrint; let createRoot; let onClose; let listeners;
beforeAll(async () => {
  installMiniDom();
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  globalThis.React = React;
  ({ createRoot } = await import('react-dom/client'));
  ({ default: CashBillPrint } = await import('./CashBillPrint.jsx'));
});
beforeEach(() => {
  vi.useFakeTimers();
  onClose = vi.fn(); listeners = {};
  window.print = vi.fn();
  window.addEventListener = (name, fn) => { (listeners[name] ??= new Set()).add(fn); };
  window.removeEventListener = (name, fn) => { listeners[name]?.delete(fn); };
});
afterEach(async () => { if (root) await act(async () => root.unmount()); root = null; vi.useRealTimers(); });
const show = async (props) => {
  const box = document.createElement('div'); document.body.appendChild(box);
  root = createRoot(box);
  await act(async () => { root.render(<CashBillPrint sale={{ id: 'SAL-1', items: [], totalAmount: 0 }} onClose={onClose} {...props} />); });
  await act(async () => { vi.advanceTimersByTime(1000); });
  return box;
};
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];

describe('after-sale slip: the print call', () => {
  it('prints once by itself and closes when printing is done', async () => {
    await show({ autoPrint: true });
    expect(window.print).toHaveBeenCalledTimes(1);
    expect(onClose).not.toHaveBeenCalled();
    listeners.afterprint.forEach((fn) => fn());
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  it('does not print by itself when not asked to, or in a preview', async () => {
    await show({});
    await act(async () => root.unmount());
    await show({ autoPrint: true, previewMode: true });
    expect(window.print).not.toHaveBeenCalled();
  });

  it('the PRINT button prints', async () => {
    const box = await show({});
    const button = walk(box, (n) => n.nodeName?.toUpperCase() === 'BUTTON' && n.textContent.includes('PRINT'))[0];
    await act(async () => { props(button).onClick({}); });
    expect(window.print).toHaveBeenCalledTimes(1);
  });
});
