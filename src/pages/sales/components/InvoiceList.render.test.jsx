import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter } from 'react-router-dom';

/**
 * Smoke test for the Sales history additions (sales-09): the Revenue
 * comparison line and the Best sellers card render from the list's own sales.
 */
vi.mock('../../../lib/supabase', () => ({ supabase: { rpc: () => Promise.resolve({ data: [], error: null }) } }));

globalThis.React = React;
const { default: InvoiceList } = await import('./InvoiceList.jsx');
const { todayISOInAppTZ } = await import('../../../lib/utils');
const { addDays } = await import('../../../lib/dashboardFigures');

const text = (html) => html.replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');
const render = (sales) => text(renderToStaticMarkup(
  <MemoryRouter><InvoiceList sales={sales} clients={[]} /></MemoryRouter>,
));

describe('Sales history renders', () => {
  const today = todayISOInAppTZ();
  const lastWeek = addDays(today, -7);
  const line = (id, name, quantity, rate) => ({ id, name, quantity, rate });

  it('best sellers for today, ranked by value', () => {
    const t = render([
      { id: 'SAL-1', date: today, totalAmount: 300, paymentStatus: 'PAID', items: [line('a', 'Item A', 2, 100), line('b', 'Item B', 10, 10)] },
      { id: 'SAL-2', date: today, totalAmount: 50, paymentStatus: 'VOIDED', items: [line('b', 'Item B', 50, 10)] },
    ]);
    expect(t).toContain('Best sellers today');
    expect(t.indexOf('Item A')).toBeLessThan(t.indexOf('Item B'));
    expect(t).toContain('Top 2 made');
  });

  it('revenue compared with the same weekday last week, earlier in the day', () => {
    const t = render([
      { id: 'SAL-1', date: today, totalAmount: 1200, paymentStatus: 'PAID', items: [] },
      // Midnight-ish last week: always before "now" in the day.
      { id: 'SAL-0', date: lastWeek, created_at: `${lastWeek}T00:00:00+05:30`, totalAmount: 1000, paymentStatus: 'PAID', items: [] },
    ]);
    expect(t).toMatch(/▲ ₹200(\.00)? \(20%\) vs last \w+day/);
    expect(t).toContain('same time');
  });

  it('a bill that does not count says why: voided, refunded, cancelled or failed', () => {
    const bill = (over) => render([{ id: 'SAL-1', date: today, totalAmount: 1200, items: [], ...over }]);
    const badge = (over) => bill(over).match(/₹1,200(?:\.00)? (Paid|Pending|Voided|Refunded|Cancelled|Failed)\b/)?.[1];
    expect(badge({ paymentStatus: 'PAID' })).toBe('Paid');
    expect(badge({ paymentStatus: 'VOIDED' })).toBe('Voided');
    expect(badge({ paymentStatus: 'PAID', status: 'VOIDED' })).toBe('Voided');
    expect(badge({ paymentStatus: 'PAID', voided_at: `${today}T10:00:00Z` })).toBe('Voided');
    expect(badge({ paymentStatus: 'REFUNDED' })).toBe('Refunded');
    expect(badge({ paymentStatus: 'PAID', status: 'REFUNDED' })).toBe('Refunded');
    expect(badge({ paymentStatus: 'CANCELLED' })).toBe('Cancelled');
    expect(badge({ paymentStatus: 'FAILED' })).toBe('Failed');
    // The filter button above the list holds all of them.
    expect(bill({ paymentStatus: 'VOIDED' })).toMatch(/ Voided 1 /);
    expect(bill({ paymentStatus: 'PAID' })).not.toMatch(/ Voided \d/);
  });

  it('Revenue leaves out a voided bill, but not one whose goods came back', () => {
    const kept = { id: 'SAL-1', date: today, totalAmount: 1200, paymentStatus: 'PAID', items: [] };
    const html = (extra, returned) => text(renderToStaticMarkup(
      <MemoryRouter><InvoiceList sales={[kept, { ...kept, id: 'SAL-2', totalAmount: 500, ...extra }]} clients={[]} returnedSaleIds={new Set(returned)} /></MemoryRouter>,
    ));
    expect(html({ paymentStatus: 'VOIDED' }, [])).toMatch(/Revenue ₹1,200/);
    expect(html({}, ['SAL-2'])).toMatch(/Revenue ₹1,700/);
  });

  it('nothing to compare with keeps the plain caption', () => {
    const t = render([{ id: 'SAL-1', date: today, totalAmount: 1200, paymentStatus: 'PAID', items: [] }]);
    expect(t).toContain('voided bills left out');
    expect(t).not.toContain('vs last');
  });
});
