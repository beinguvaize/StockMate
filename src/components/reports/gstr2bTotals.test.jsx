import React, { act } from 'react';
import { afterEach, beforeEach, expect, it, vi } from 'vitest';
import { installMiniDom } from '../../test/miniDom';

/** The GSTR-2B table: its Total row adds up every money column, "Diff" too. */
globalThis.React = React;
const G = '32AAAAA0000A1Z5';
const seen = vi.hoisted(() => ({ tab: null }));
const bill = (id, bill_no, tax) => ({ id, supplier_id: 's1', bill_no, date: '2026-12-01', total_amount: 1000 + 2 * tax, taxable_amount: 1000, cgst_amount: tax, sgst_amount: tax, igst_amount: 0, itc_eligible: true });
const TABLES = { purchases: [bill('A', 'B1', 90), bill('B', 'B2', 25)], suppliers: [{ id: 's1', name: 'Supplier', gstin: G }] };
vi.mock('./useReportData', () => ({ default: ({ table }) => ({ data: TABLES[table], loading: false, error: null, refetch() {} }) }));
vi.mock('./PremiumReportView', () => ({ default: ({ tabs }) => { seen.tab = tabs[0]; return null; } }));
vi.mock('./ReportPeriodBar', () => ({ default: () => null, useReportPeriod: () => ({ range: {} }) }));
vi.mock('../../lib/gstPeriod', () => ({ gstFetchWindow: () => ({}), keepInShopPeriod: (rows) => rows }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ businessProfile: { gstin: G } }) }));

let dom; let root;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const find = (el, test) => { for (const c of el.childNodes || []) { if (c.nodeType === 1 && test(props(c) || {})) return c; const f = find(c, test); if (f) return f; } return null; };
beforeEach(() => { dom = installMiniDom(); seen.tab = null; });
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); });

const show = async (invoices) => {
  const { createRoot } = await import('react-dom/client');
  const { default: Report } = await import('./GSTR2BReconReport.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<Report />); });
  const inv = ([inum, tax]) => ({ inum, val: 1000, items: [{ txval: 1000, camt: tax, samt: tax }] });
  const file = { name: '2b.json', text: async () => JSON.stringify({ data: { docdata: { b2b: [{ ctin: G, inv: invoices.map(inv) }] } } }) };
  await act(async () => { await props(find(dom.container, (p) => p.type === 'file')).onChange({ target: { files: [file] } }); });
  return seen.tab;
};

it('every money column of the table has its total', async () => {
  // B1 is in the file with less tax, B2 is not in it, F9 is only in the file.
  const { columns, data, totals } = await show([['B1', 80], ['F9', 10]]);
  const money = columns.filter((c) => c.type === 'currency').map((c) => c.key);
  expect(data).toHaveLength(3);
  expect(totals).toEqual(Object.fromEntries(money.map((k) => [k, data.reduce((a, r) => a + r[k], 0)])));
  expect(totals).toMatchObject({ booksItc: 230, b2bItc: 180, diff: 50 });
});

it('differences that cancel to the paisa: the total is 0, not -0', async () => {
  // -0.02 + 0.12 - 0.10, added up as the computer does, is a hair below nothing.
  const { data, totals } = await show([['B1', 90.01], ['B2', 24.94], ['F9', 0.05]]);
  const sum = data.reduce((a, r) => a + r.diff, 0);
  expect(sum).toBeLessThan(0);
  expect(sum).toBeGreaterThan(-0.005);
  expect(Object.is(totals.diff, 0)).toBe(true);
});
