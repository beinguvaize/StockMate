import React from 'react';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter } from 'react-router-dom';

const tenant = vi.hoisted(() => ({ id: null }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: tenant.id }) }));

globalThis.React = React;
const { summarise, reportText } = await import('./report');
const { DEMO_TENANT_ID, STATS_KEY, RING_KEY, FLAG_KEY } = await import('./shadow');
const { default: RustCoreDiagnostics } = await import('../../pages/RustCoreDiagnostics.jsx');

const STATS = {
  since: '2026-12-14T03:00:00.000Z',
  where: {
    'pos-screen': { compared: 40, same: 38, different: 2, coreError: 0, failed: 0, skipped: { quantity: 1 }, classes: { 'float-half-paisa': 2 } },
    receipt: { compared: 5, same: 3, different: 2, coreError: 0, failed: 0, skipped: { 'delivery-fee-not-stored': 4 }, classes: { 'print-ignores-bill-discount': 1, 'print-gst-halves': 1 } },
  },
};
const DIFFS = [
  { at: '2026-12-14T03:01:00.000Z', where: 'pos-screen', cls: 'float-half-paisa', known: true, input: { lines: [{ quantity: 1, price: 1.005, taxRate: 0 }] }, fields: ['total'], web: { total: 100 }, core: { total: 101 } },
  // a stage 1 entry: no where, no class
  { at: '2026-12-13T10:00:00.000Z', fields: ['total'], web: { total: 100 }, core: { total: 101 } },
];

describe('the summary', () => {
  it('counts per place, known causes first, skips by reason', () => {
    const s = summarise(STATS, DIFFS);
    expect(s.rows.map((r) => r.where)).toEqual(['pos-screen', 'pos', 'receipt', 'invoice']);
    expect(s.rows[2]).toMatchObject({ compared: 5, different: 2, skipped: 4 });
    expect(s.classes.map((c) => [c.cls, c.known, c.n])).toEqual([
      ['float-half-paisa', true, 2], ['print-ignores-bill-discount', false, 1], ['print-gst-halves', false, 1],
    ]);
    expect(s.unknownDifferences).toBe(2);
    expect(s.recent[0].where).toBeUndefined(); // newest first: the list is stored oldest first
  });

  it('the copied text is plain, numbers only, and labels what is known', () => {
    const t = reportText(STATS, DIFFS, { appVersion: '9.9.9', switchOn: true, now: '2026-12-14T04:00:00.000Z' });
    expect(t).toContain('App version 9.9.9');
    expect(t).toMatch(/receipt\s+5\s+3\s+4\s+2\s+0\s+0/);
    expect(t).toContain('[known]     float-half-paisa: 2 (pos-screen 2)');
    expect(t).toContain('[NOT KNOWN] print-ignores-bill-discount: 1 (receipt 1)');
    expect(t).toContain('receipt: delivery-fee-not-stored 4');
    expect(t).toContain('pos-screen float-half-paisa (known): total 1.00 vs 1.01');
    expect(t).not.toMatch(/<|>/);
    expect(reportText({}, [], {})).toContain('Differences by cause:\n  none');
  });
});

describe('the diagnostics page', () => {
  afterEach(() => { delete globalThis.localStorage; });
  const render = () => renderToStaticMarkup(<MemoryRouter><RustCoreDiagnostics /></MemoryRouter>);

  it('is for the demo shop only', () => {
    tenant.id = '11111111-2222-3333-4444-555555555555';
    expect(render()).toContain('only for the demo shop');
  });

  it('shows the counts, the causes and the copy button', () => {
    tenant.id = DEMO_TENANT_ID;
    const m = new Map([[STATS_KEY, JSON.stringify(STATS)], [RING_KEY, JSON.stringify(DIFFS)], [FLAG_KEY, '1']]);
    globalThis.localStorage = { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, v), removeItem: (k) => m.delete(k) };
    const h = render();
    expect(h).toContain('Copy report');
    expect(h).toContain('Check in this browser: <b>on</b>');
    expect(h).toContain('NOT KNOWN');
    expect(h).toContain('delivery-fee-not-stored');
    expect(h).toContain('2 differences not of a known kind');
  });
});
