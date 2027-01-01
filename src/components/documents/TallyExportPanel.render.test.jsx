import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/** Export to Tally: after the download the page says how many bills have no saved GST. */
vi.mock('../../lib/supabase', () => ({ supabase: {} }));
globalThis.React = React;

const day = new Date().toISOString().slice(0, 10);
const bill = (id, over = {}) => ({ id, date: day, totalAmount: 118, tax: null, customerInfo: { name: 'Asha' }, ...over });
let dom; let root; let act; let Panel; let files;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps'))];
const all = (el, test, out = []) => { for (const c of el.childNodes || []) { if (c.nodeType === 1) { if (test(props(c) || {}, c)) out.push(c); all(c, test, out); } } return out; };
const button = () => all(dom.container, (p, el) => !!p.onClick && el.textContent.includes('Download'))[0];
const text = () => dom.container.textContent;
const reads = (rows) => ({
  sales: async () => ({ data: rows, error: null, complete: true }),
  invoices: async () => ({ data: [], error: null, complete: true }),
  gstr1: async () => ({ tax_mode: 'INCLUSIVE', bills: [] }),
});
const show = (sales, rows = sales) => act(async () => root.render(<Panel sales={sales} reads={reads(rows)} />));

beforeEach(async () => {
  dom = installMiniDom(); files = [];
  vi.spyOn(URL, 'createObjectURL').mockImplementation((b) => { files.push(b); return 'blob:x'; });
  vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
  ({ act } = await import('react'));
  const { createRoot } = await import('react-dom/client');
  ({ default: Panel } = await import('./TallyExportPanel'));
  root = createRoot(dom.container);
});
afterEach(async () => { await act(async () => root.unmount()); dom.cleanup(); vi.restoreAllMocks(); });

describe('Export to Tally', () => {
  it('says how many bills in the file have GST that was never saved', async () => {
    // V is voided and not in the file, so it is not counted.
    await show([bill('A'), bill('B'), bill('C', { tax: 18 }), bill('V', { voided_at: day })]);
    expect(text()).not.toContain('never saved');
    await act(async () => props(button()).onClick());
    expect(files).toHaveLength(1);
    expect(text()).toContain('2 bills in this file have GST that was never saved. It is inside Sales in the file.');
  });

  it('says nothing when every bill has its GST, and drops the note when the period changes', async () => {
    await show([bill('A', { tax: 18 })]);
    await act(async () => props(button()).onClick());
    expect(files).toHaveLength(1);
    expect(text()).not.toContain('never saved');
    await show([bill('A')]);
    await act(async () => props(button()).onClick());
    expect(text()).toContain('1 bill in this file has GST that was never saved.');
    const from = all(dom.container, (p) => p.type === 'date')[0];
    // A day that is never the default (on 1 April the period already starts today).
    await act(async () => props(from).onChange({ target: { value: '2000-01-01' } }));
    expect(text()).not.toContain('never saved');
  });

  it('one damaged bill, its GST above its total, does not stop the download', async () => {
    await show([bill('A', { totalAmount: 100, tax: 130 }), bill('B', { tax: 18 })]);
    expect(text()).not.toContain('would not balance');
    await act(async () => props(button()).onClick());
    expect(files).toHaveLength(1);
  });
});
