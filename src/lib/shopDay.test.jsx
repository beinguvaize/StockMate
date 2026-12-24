import React from 'react';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { installMiniDom } from '../test/miniDom.js';

vi.mock('./supabase', () => ({ supabase: {} }));
globalThis.React = React;
const { expiryDates } = await import('./expiryAtRisk');
const { default: DeliveryFields } = await import('../pages/sales/components/pos/DeliveryFields.jsx');
const { default: ReportFilterBar } = await import('../components/reports/ReportFilterBar.jsx');

/** Until 05:30 in India the UTC date is still yesterday's. */
beforeEach(() => { vi.useFakeTimers({ toFake: ['Date'], now: new Date('2026-12-10T02:00:00+05:30') }); });
afterEach(() => { vi.useRealTimers(); });

describe('02:00 in the shop: its own day, not the day before', () => {
  it('expiry: what ran out yesterday is expired, and 30 days count from today', () => {
    expect(expiryDates()).toEqual({ today: '2026-12-10', in30: '2027-01-09' });
    expect(expiryDates(Date.parse('2026-12-10T12:00:00+05:30'))).toEqual({ today: '2026-12-10', in30: '2027-01-09' });
  });

  it('a delivery cannot be dated yesterday', () => {
    expect(renderToStaticMarkup(<DeliveryFields deliveryDetails={{ date: '' }} setDeliveryDetails={() => {}} />)).toContain('min="2026-12-10"');
  });

  it('a duplicated purchase, and the expiry marks on New sale', () => {
    const src = (p) => readFileSync(fileURLToPath(new URL(p, import.meta.url)), 'utf8');
    expect(src('../pages/purchases/index.jsx')).toContain('initialData={{ ...dupTarget, date: todayISOInAppTZ() }}');
    expect(src('../pages/sales/components/InvoiceBuilder.jsx')).toContain('const todayStr = todayISOInAppTZ();');
  });
});

describe('the report date buttons', () => {
  const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
  const propsOf = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
  it.each([
    ['02:00', '2026-12-10T02:00:00+05:30'],
    ['noon', '2026-12-10T12:00:00+05:30'],
  ])('at %s: whole days of the shop, first and last day right', async (_t, now) => {
    vi.setSystemTime(new Date(now));
    const dom = installMiniDom();
    const { act } = await import('react');
    const root = (await import('react-dom/client')).createRoot(dom.container);
    let filters = { datePreset: 'CUSTOM', dateRange: {} };
    const got = {};
    try {
      await act(async () => { root.render(<ReportFilterBar filters={filters} setFilters={(f) => { filters = f(filters); }} />); });
      for (const label of ['Today', 'This Week', 'This Month', 'This Quarter', 'This Year']) {
        const button = walk(dom.container, (n) => n.tagName === 'BUTTON' && n.textContent.trim() === label)[0];
        await act(async () => { propsOf(button).onClick({}); });
        got[label] = Object.values(filters.dateRange).join(' ');
      }
    } finally { await act(async () => root.unmount()); dom.cleanup(); }
    expect(got).toEqual({
      Today: '2026-12-10 2026-12-10', 'This Week': '2026-12-07 2026-12-13', 'This Month': '2026-12-01 2026-12-31',
      'This Quarter': '2026-10-01 2026-12-31', 'This Year': '2026-01-01 2026-12-31',
    });
  });
});
