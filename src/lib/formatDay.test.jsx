/** A plain date is the same day wherever the browser is; a timestamp is read on the shop's day. */
import { describe, it, expect, vi, beforeAll, afterAll, afterEach } from 'vitest';
import React, { act } from 'react';
import { installMiniDom } from '../test/miniDom';
import { formatDay } from './formatDay';
import { formatDate } from './utils';
import { payLines } from '../components/reports/payRunRows';

const { createRoot } = await import('react-dom/client');
const { default: ReportTable } = await import('../components/reports/ReportTable');

// The suite runs on India time; these set the browser's zone themselves.
const ZONES = ['America/Halifax', 'UTC', 'Asia/Kolkata'];
const usual = process.env.TZ;

describe.each(ZONES)('dates on a browser in %s', (zone) => {
  let root;
  beforeAll(() => { process.env.TZ = zone; });
  afterAll(() => { process.env.TZ = usual; });
  afterEach(async () => {
    if (root) await act(async () => { root.unmount(); });
    root = null; vi.restoreAllMocks();
  });

  it('is really on that zone', () => {
    const hours = { 'America/Halifax': 4, UTC: 0, 'Asia/Kolkata': -5.5 }[zone];
    expect(new Date('2026-12-24T12:00:00Z').getTimezoneOffset()).toBe(hours * 60);
  });

  it('a plain date is that day', () => {
    expect(formatDay('2026-12-24')).toBe('24 Dec 2026');
    expect(formatDate('2026-12-24')).toContain('24');
  });

  it('a timestamp is the shop\'s day', () => {
    // 01:00 on the 25th in India, the 24th in UTC and in Halifax.
    expect(formatDay('2026-12-24T19:30:00.000Z')).toBe('25 Dec 2026');
    expect(formatDay('2026-12-24 19:30:00+00')).toBe('25 Dec 2026');
  });

  it('nothing and nonsense are blank', () => {
    expect(formatDay('')).toBe('');
    expect(formatDay(null)).toBe('');
    expect(formatDay('soon')).toBe('');
  });

  it('a report table shows the day saved', async () => {
    const dom = installMiniDom();
    root = createRoot(dom.container);
    await act(async () => { root.render(<ReportTable columns={[{ key: 'date', label: 'Date', type: 'date' }]} data={[{ id: 'a', date: '2026-12-24' }]} />); });
    expect(dom.container.textContent).toContain('24 Dec 2026');
    expect(dom.container.textContent).not.toContain('23 Dec');
  });
});

it('an old pay row keeps its person in the name the exports read', () => {
  const [row] = payLines([{ id: 'o1', employeeId: 'e9', month: 'November', amount: 450 }]);
  expect(row.employeeName).toBe('e9');
});
