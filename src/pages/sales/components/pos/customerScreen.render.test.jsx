import React, { act } from 'react';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { installMiniDom } from '../../../../test/miniDom';
import { formatCurrency } from '../../../../lib/utils';

// The customer screen is a second window. Once opened it follows the payment
// pane, and asks for nothing when the pane no longer does.
vi.mock('qrcode.react', () => ({ QRCodeSVG: ({ value }) => <i data-qr={value} /> }));
globalThis.React = React;
const { default: PaymentPane } = await import('./PaymentPane');
const { default: PayQrScreen } = await import('../../../embed/PayQrScreen');
const { MemoryRouter } = await import('react-router-dom');

const all = (n, out = []) => { for (const c of n.childNodes || []) { if (c.nodeType === 1) { out.push(c); all(c, out); } } return out; };
const props = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps'))] || {};

let done;
afterEach(async () => { await done?.(); done = null; });

async function mount() {
  const { container, cleanup } = installMiniDom();
  const { createRoot } = await import('react-dom/client');
  const root = createRoot(container);
  done = async () => { await act(async () => root.unmount()); cleanup(); };
  return { container, render: (el) => act(async () => root.render(el)) };
}

const pane = (over = {}) => (
  <PaymentPane money={{ label: 'Due', value: 0 }} tiles={[]} method="UPI" amount="" onAmount={() => {}} chips={[]}
    total={114.75} accounts={[]} businessProfile={{ upi_id: 'shop@bank', name: 'Test Shop' }}
    serialLines={[]} lineImeis={{}} setImei={() => {}} unitOf={() => ''} deliveryDetails={{}} {...over} />
);

async function opened() {
  const dom = await mount();
  const screen = { closed: false, postMessage: vi.fn() };
  const open = vi.fn(() => screen);
  window.open = open;
  await dom.render(pane());
  const btn = all(dom.container).find((n) => n.textContent.startsWith('Show on customer screen') && props(n).onClick);
  await act(async () => props(btn).onClick());
  return { ...dom, open, screen, last: () => screen.postMessage.mock.lastCall?.[0] };
}

describe('the customer screen follows the payment pane', () => {
  it('a new amount or discount goes to the same window at once', async () => {
    const p = await opened();
    await p.render(pane({ amount: '40' }));
    expect(p.last()).toMatchObject({ type: 'payqr', am: '40.00', tn: `Sale ${formatCurrency(40)}`, pa: 'shop@bank' });
    await p.render(pane({ total: 100 }));
    expect(p.last()).toMatchObject({ am: '100.00', tn: `Sale ${formatCurrency(100)}` });
    expect(p.screen.postMessage.mock.lastCall[1]).toBe('http://localhost');
    expect(p.open).toHaveBeenCalledTimes(1);
  });

  it.each([
    ['nothing is paid now', pane({ amount: '0' })],
    ['the method is not UPI', pane({ method: 'CASH' })],
    ['the bill is saved, held or cleared (the pane goes)', <div />],
    ['the cart is emptied', pane({ total: 0 })],
  ])('asks for nothing when %s', async (_why, next) => {
    const p = await opened();
    await p.render(next);
    expect(p.last()).toMatchObject({ type: 'payqr', am: '0.00' });
  });

  it('the next UPI bill shows on it again, and a reloaded screen is told what is asked', async () => {
    const p = await opened();
    await p.render(<div />);
    await p.render(pane({ total: 250 }));
    expect(p.last()).toMatchObject({ am: '250.00' });
    p.screen.postMessage.mockClear();
    window.dispatchEvent({ type: 'message', origin: 'http://localhost', source: p.screen, data: { type: 'payqr-ready' } });
    expect(p.last()).toMatchObject({ am: '250.00' });
  });

  it('closing or reloading the till blanks it', async () => {
    const p = await opened();
    window.dispatchEvent({ type: 'pagehide' });
    expect(p.last()).toMatchObject({ am: '0.00' });
  });
});

describe('the customer screen itself', () => {
  it('takes what the till sends, and shows no QR at nothing', async () => {
    const dom = await mount();
    const till = { postMessage: vi.fn() };
    window.opener = till;
    await dom.render(
      <MemoryRouter initialEntries={['/embed/payqr?pa=shop@bank&pn=Test%20Shop&am=114.75']}><PayQrScreen /></MemoryRouter>,
    );
    expect(till.postMessage).toHaveBeenCalledWith({ type: 'payqr-ready' }, 'http://localhost');
    const qr = () => all(dom.container).find((n) => n.getAttribute?.('data-qr'))?.getAttribute('data-qr');
    const tell = (data, over = {}) => act(async () => { window.dispatchEvent({ type: 'message', origin: 'http://localhost', source: till, data, ...over }); });
    expect(qr()).toContain('am=114.75');
    await tell({ type: 'payqr', pa: 'shop@bank', pn: 'Test Shop', am: '40.00', tn: 'Sale 40', cur: '₹' });
    expect(qr()).toContain('am=40.00');
    await tell({ type: 'payqr', am: '9.00', pa: 'evil@bank' }, { origin: 'http://elsewhere' });
    expect(qr()).toContain('am=40.00');
    await tell({ type: 'payqr', am: '0.00' });
    expect(qr()).toBeUndefined();
    expect(dom.container.textContent).toContain('Test Shop');
    window.opener = null;
  });
});
