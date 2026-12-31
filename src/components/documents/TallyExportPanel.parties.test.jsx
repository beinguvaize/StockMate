import React from 'react';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

vi.mock('../../lib/supabase', () => ({ supabase: {} }));
globalThis.React = React;
const { default: TallyExportPanel } = await import('./TallyExportPanel.jsx');

let dom; let root; let act;
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); vi.restoreAllMocks(); });

const ok = async () => ({ data: [] });
const reads = { sales: ok, invoices: ok, gstr1: async () => ({ bills: [], tax_mode: 'EXCLUSIVE' }) };
const today = new Date().toISOString().slice(0, 10);

describe('the party ledgers in the downloaded file', () => {
  it('carry the GSTIN of clients and suppliers as their tables hold them', async () => {
    dom = installMiniDom();
    ({ act } = await import('react'));
    let file;
    vi.spyOn(URL, 'createObjectURL').mockImplementation((b) => { file = b; return 'blob:x'; });
    vi.spyOn(URL, 'revokeObjectURL').mockImplementation(() => {});
    const { createRoot } = await import('react-dom/client');
    root = createRoot(dom.container);
    await act(async () => {
      root.render(<TallyExportPanel reads={reads}
        clients={[{ id: 'c1', name: 'Test Buyer', gstin: '32AAAAA0000A1Z5' }]}
        suppliers={[{ id: 's1', name: 'Test Supplier', gstin: '29BBBBB0000B1Z5' }]}
        purchases={[{ id: 'p1', date: today, supplier_id: 's1', total_amount: 118, tax_amount: 18 }]} />);
    });
    const button = walk(dom.container, (n) => n.nodeName === 'BUTTON' && /download/i.test(n.textContent))[0];
    await act(async () => { await props(button).onClick(); });
    const xml = await file.text();
    expect(xml).toContain('<PARTYGSTIN>32AAAAA0000A1Z5</PARTYGSTIN>');
    expect(xml).toContain('<PARTYGSTIN>29BBBBB0000B1Z5</PARTYGSTIN>');
  });
});
