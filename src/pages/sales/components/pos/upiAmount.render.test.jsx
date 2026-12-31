import React, { act } from 'react';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { installMiniDom } from '../../../../test/miniDom';
import { formatCurrency } from '../../../../lib/utils';

// UPI at the counter with a smaller "Amount received": the bill is saved part
// paid, so the QR must ask for that part and not for the whole bill.
vi.mock('qrcode.react', () => ({ QRCodeSVG: ({ value }) => <i data-qr={value} /> }));
globalThis.React = React;
const { default: PaymentPane } = await import('./PaymentPane');

const all = (n, out = []) => { for (const c of n.childNodes || []) { if (c.nodeType === 1) { out.push(c); all(c, out); } } return out; };
const props = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps'))] || {};

let done;
afterEach(async () => { await done?.(); done = null; });

async function show(amount, total) {
  const { container, cleanup } = installMiniDom();
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  const screen = { closed: false, postMessage: vi.fn() };
  const open = vi.fn(() => screen);
  globalThis.window.open = open;
  const { createRoot } = await import('react-dom/client');
  const root = createRoot(container);
  await act(async () => root.render(
    <PaymentPane money={{ label: 'Due', value: total }} tiles={[]} method="UPI" amount={amount} onAmount={() => {}} chips={[]}
      total={total} accounts={[]} businessProfile={{ upi_id: 'shop@bank', name: 'Test Shop' }}
      serialLines={[]} lineImeis={{}} setImei={() => {}} unitOf={() => ''} deliveryDetails={{}} />,
  ));
  done = async () => { await act(async () => root.unmount()); cleanup(); };
  const qr = all(container).find((n) => n.getAttribute?.('data-qr'));
  if (!qr) return { qr: null, text: container.textContent, button: container.textContent.includes('Show on customer screen') };
  const panel = qr.parentNode.parentNode;
  const btn = all(panel).find((n) => n.textContent.startsWith('Show on customer screen') && props(n).onClick);
  await act(async () => props(btn).onClick());
  const uri = new URL(qr.getAttribute('data-qr'));
  // The screen is told when it says it is ready; its address carries no amount.
  window.dispatchEvent({ type: 'message', origin: 'http://localhost', source: screen, data: { type: 'payqr-ready' } });
  const told = screen.postMessage.mock.lastCall[0];
  return {
    qr: uri.searchParams.get('am'), note: uri.searchParams.get('tn'), shown: panel.textContent,
    screenAm: told.am, screenNote: told.tn,
  };
}

describe('the counter UPI QR asks for what is paid now', () => {
  it.each([
    ['', 114.75, 114.75],
    ['40', 114.75, 40],
    ['500', 114.75, 114.75],
    ['40.5', 114.75, 40.5],
    ['114.75', 115, 114.75], // bill rounded up to 115
    ['114.7', 114.75, 114.7],
    ['115', 114.999999, 114.999999], // the same to the paisa: the bill
  ])('typed "%s" on a bill of %s asks %s', async (typed, total, pays) => {
    const p = await show(typed, total);
    expect(p.qr).toBe(pays.toFixed(2));
    expect(p.screenAm).toBe(pays.toFixed(2));
    expect(p.note).toBe(`Sale ${formatCurrency(pays)}`);
    expect(p.screenNote).toBe(p.note);
    expect(p.shown).toContain(formatCurrency(pays));
  });

  it('nothing paid now: no QR and no customer screen', async () => {
    const p = await show('0', 114.75);
    expect(p.qr).toBeNull();
    expect(p.button).toBe(false);
  });
});
