import React, { act } from 'react';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter, Routes, Route } from 'react-router-dom';
import { installMiniDom } from '../test/miniDom';

/** Nothing is connected to the invoice portal: no screen offers an IRN or shows one as made. */
const live = vi.hoisted(() => ({ on: false }));
vi.mock('../lib/eInvoice', async (real) => ({ ...(await real()), get E_INVOICING_LIVE() { return live.on; } }));
let profile = {}; let inv = {};
vi.mock('../lib/supabase', () => ({ supabase: { from: () => ({ select: () => ({ eq: () => ({ eq: () => ({ eq: () => Promise.resolve({ data: [], error: null }) }) }) }) }) } }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 'T1', currentTenant: { plan: 'PRO' }, businessProfile: profile, updateBusinessProfile: async () => ({}) }) }));
vi.mock('../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: () => {} }) }));
vi.mock('../hooks/useSales', () => ({ useSales: () => ({ invoices: [inv], salesReturns: [], loading: false }) }));
vi.mock('../hooks/usePeople', () => ({ usePeople: () => ({ clients: [], users: [] }) }));

globalThis.React = React;
const { default: InvoiceDetail } = await import('./invoices/InvoiceDetail.jsx');
const { default: BusinessPanel } = await import('./settings/BusinessPanel.jsx');
const detail = () => renderToStaticMarkup(
  <MemoryRouter initialEntries={['/invoices/I1']}><Routes><Route path="/invoices/:invoiceId" element={<InvoiceDetail />} /></Routes></MemoryRouter>);
const theSwitch = () => renderToStaticMarkup(<BusinessPanel />).match(/<button[^>]*aria-label="Auto-generate IRN for every invoice"[^>]*>/)[0];

const IRN = 'abcdef0123456789abcdef';
beforeEach(() => {
  live.on = false;
  profile = { name: 'Shop', gst_no: '29AAAAA0000A1Z5', state: 'Karnataka', auto_irn_enabled: false };
  inv = { id: 'I1', invoice_number: 'I1', invoice_date: '2026-11-24', created_at: '2026-11-24T04:42:00Z', grand_total: 100, taxable_amount: 100, paid_amount: 0, items: [] };
});

describe('one invoice', () => {
  it.each([undefined, 'FAILED', 'PENDING', 'PROCESSING', 'SUCCESS'])('status %s: not available, no button, no number', (irn_status) => {
    Object.assign(inv, { irn_status }, irn_status === 'SUCCESS' && { irn: IRN, ack_no: '778899', ack_date: '2026-11-25T05:00:00Z', signed_qr: 'QRQRQR' });
    const h = detail();
    expect(h).toContain('E-invoicing is not available yet');
    expect(h).not.toMatch(/Generate IRN|Generated|IRN generated|Queued for NIC|abcdef0123|778899|QRQRQR/);
  });
  it('with a real connection it is all there again', () => {
    live.on = true;
    for (const irn_status of [undefined, 'FAILED', 'NOT_APPLICABLE']) {
      Object.assign(inv, { irn_status, status: 'ISSUED' });
      expect(detail()).toContain('Generate IRN');
      inv.status = 'CANCELLED';
      expect(detail()).not.toContain('Generate IRN');
      inv.status = 'ISSUED';
    }
    Object.assign(inv, { irn_status: 'SUCCESS', irn: IRN, ack_no: '778899' });
    expect(detail()).toMatch(/Generated · abcdef0123/);
  });
});

describe('Settings, Business', () => {
  it('off: cannot be switched on', () => {
    expect(theSwitch()).toContain('disabled=""');
    expect(renderToStaticMarkup(<BusinessPanel />)).toContain('E-invoicing is not available yet.');
  });
  it('already on: can be switched off, and says so', () => {
    profile.auto_irn_enabled = true;
    expect(theSwitch()).not.toContain('disabled=""');
    expect(renderToStaticMarkup(<BusinessPanel />)).toContain('While this is on, invoices are refused. Switch this off and save.');
  });
  it('switched off but not saved: still open, and the sentence stays until it is saved', async () => {
    profile.auto_irn_enabled = true;
    const dom = installMiniDom();
    const { createRoot } = await import('react-dom/client');
    const root = createRoot(dom.container);
    const find = (el) => { for (const c of el.childNodes || []) { if (c.nodeType !== 1) continue; const p = c[Object.keys(c).find((k) => k.startsWith('__reactProps'))]; const hit = p?.role === 'switch' && /IRN/.test(p['aria-label']) ? p : find(c); if (hit) return hit; } return null; };
    try {
      await act(async () => root.render(<BusinessPanel />));
      await act(async () => find(dom.container).onClick());
      expect(find(dom.container)).toMatchObject({ 'aria-checked': false, disabled: false });
      expect(dom.container.textContent).toContain('Switch this off and save.');
      await act(async () => find(dom.container).onClick());
      expect(find(dom.container)['aria-checked']).toBe(true);
      await act(async () => find(dom.container).onClick());
      profile = { ...profile, auto_irn_enabled: false };   // saved
      await act(async () => root.render(<BusinessPanel key="saved" />));
      expect(find(dom.container).disabled).toBe(true);
      expect(dom.container.textContent).not.toContain('Switch this off and save.');
    } finally { await act(async () => root.unmount()); dom.cleanup(); }
  });
  it('with a real connection it can be switched on', () => {
    live.on = true;
    expect(theSwitch()).not.toContain('disabled=""');
  });
});
