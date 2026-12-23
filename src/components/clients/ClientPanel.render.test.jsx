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
  it('sits inside the balance card, above Statement, with the amount and bill count', () => {
    const h = html({ id: 'c1', name: 'Ravi', _out: 1500, _facts: { unpaid: [bill('a'), bill('b'), bill('c')], payments: [] } });
    expect(h.indexOf('Send a payment reminder')).toBeGreaterThan(-1);
    expect(h.indexOf('Collect payment')).toBeGreaterThan(-1);
    expect(h.indexOf('Collect payment')).toBeLessThan(h.indexOf('>Statement<'));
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

  it('shows the balance as the first card, red for owes and green for an advance, never a minus', () => {
    const owes = html({ id: 'c1', name: 'Ravi', _out: 18450, _facts: { unpaid: [], payments: [] } });
    expect(owes).toContain('aria-label="Owes you 18,450 rupees"');
    expect(owes).toContain('bg-bad-soft');
    expect(owes.indexOf('client-balance-card')).toBeLessThan(owes.indexOf('Send a payment reminder'));
    const adv = html({ id: 'c2', name: 'Ravi', _out: -2000, _facts: { unpaid: [], payments: [] } });
    expect(adv).toContain('aria-label="Advance 2,000 rupees"');
    expect(adv).toContain('bg-good-soft');
    expect(adv).not.toContain('−₹2,000');
    expect(adv).not.toContain('Collect payment');
  });

  it('sub-line agrees with the state when there are no unpaid bills', () => {
    const owes = html({ id: 'c1', name: 'Ravi', _out: 900, _age: null, _facts: { unpaid: [], payments: [] } });
    expect(owes).toContain('No unpaid bills on record');
    expect(owes).not.toContain('Nothing outstanding');
    const adv = html({ id: 'c2', name: 'Ravi', _out: -900, _age: null, _facts: { unpaid: [], payments: [] } });
    expect(adv).toContain('Advance held');
  });

  it('a balance within 0.50 reads Settled, with no Collect or reminder', () => {
    const h = html({ id: 'c3', name: 'Ravi', _out: 0.3, _facts: { unpaid: [], payments: [] } });
    expect(h).toContain('Settled');
    expect(h).not.toContain('Collect payment');
    expect(h).not.toContain('Send a payment reminder');
  });
});
