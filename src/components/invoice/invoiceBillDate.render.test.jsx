/** A bill dated 10 Dec, entered on 24 Dec, prints 10 Dec in every design. */
// @vitest-environment node
import { describe, it, expect, vi } from 'vitest';
import React from 'react';
import { renderToStaticMarkup } from 'react-dom/server';

vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1', currentTenant: { name: 'Shop' }, businessProfile: {} }) }));
vi.mock('../../lib/supabase', () => ({ supabase: {} }));

const { default: InvoiceTemplate } = await import('./InvoiceTemplate');
const { LEGACY_INVOICE, LEGACY_CLIENT, LEGACY_SHOPS } = await import('./legacyPrint.cases.js');

const invoice = { ...LEGACY_INVOICE, invoice_date: '2026-12-10', date: '2026-12-24T09:30:00Z', due_date: '2026-12-25' };
const print = (design) => renderToStaticMarkup(
  <InvoiceTemplate invoice={invoice} businessProfile={LEGACY_SHOPS.registered} client={LEGACY_CLIENT} themeOverride={design} previewMode />,
);
const ENTERED = /24\/12\/2026|24 Dec 2026/;
const BILLED = /10\/12\/2026|10 Dec 2026/;

describe('the date printed on a backdated bill', () => {
  it.each(['classic', 'modern', 'compact', 'letterhead', 'model-classic', 'model-modern', 'model-bold', 'model-compact'])('%s prints the bill date', (design) => {
    const html = print(design);
    expect(html).toMatch(BILLED);
    expect(html).not.toMatch(ENTERED);
  });
});
