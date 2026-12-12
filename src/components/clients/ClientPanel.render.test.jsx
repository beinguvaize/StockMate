import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

vi.mock('../ui/SidePanel', () => ({ default: ({ children }) => <div>{children}</div> }));

import ClientPanel from './ClientPanel';

globalThis.React = React;

const bill = (id) => ({ id, due: 500, paid: 0, date: '2026-12-01' });
const html = (row, can = { collect: true }) => renderToStaticMarkup(
  <ClientPanel row={row} summary={null} can={can} onClose={() => {}} onCollect={() => {}} onStatement={() => {}} onRemind={() => {}} />,
);

describe('ClientPanel reminder card', () => {
  it('sits above Collect payment and Statement, with the amount and bill count', () => {
    const h = html({ id: 'c1', name: 'Ravi', _out: 1500, _facts: { unpaid: [bill('a'), bill('b'), bill('c')], payments: [] } });
    expect(h.indexOf('Send a payment reminder')).toBeGreaterThan(-1);
    expect(h.indexOf('Send a payment reminder')).toBeLessThan(h.indexOf('Collect payment'));
    expect(h.indexOf('Send a payment reminder')).toBeLessThan(h.indexOf('>Statement<'));
    expect(h).toContain('WhatsApp or SMS · ₹1,500 due on 3 bills');
  });

  it('says "1 bill" for a single bill', () => {
    const h = html({ id: 'c1', name: 'Ravi', _out: 500, _facts: { unpaid: [bill('a')], payments: [] } });
    expect(h).toContain('WhatsApp or SMS · ₹500 due on 1 bill<');
  });

  it('is hidden when nothing is due', () => {
    const h = html({ id: 'c1', name: 'Ravi', _out: 0, _facts: { unpaid: [], payments: [] } });
    expect(h).not.toContain('Send a payment reminder');
    expect(h).not.toContain('Collect payment');
  });
});
