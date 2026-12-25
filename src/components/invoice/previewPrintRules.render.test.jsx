/**
 * On an invoice's own page the sheet is an inline preview, and "POS receipt" opens
 * over it. The preview's print rules hid everything but the full invoice window,
 * which is not open then, so the receipt printed blank. The same the other way round:
 * the page's inline receipt blanked Ctrl+P and the full invoice.
 */
import { describe, it, expect, vi, beforeAll, afterAll } from 'vitest';
import React, { act } from 'react';
import { installMiniDom } from '../../test/miniDom';
import { LEGACY_INVOICE, LEGACY_CLIENT, LEGACY_SHOPS } from './legacyPrint.cases';

vi.mock('../../hooks/useDialogClose', () => ({ default: () => {}, useDialogClose: () => {} }));

globalThis.React = React;
let uninstall;
beforeAll(() => { uninstall = installMiniDom(); globalThis.IS_REACT_ACT_ENVIRONMENT = true; });
afterAll(() => { uninstall.cleanup(); });

const mounted = async (props, name = 'InvoiceTemplate') => {
  const { createRoot } = await import('react-dom/client');
  const { default: Paper } = await (name === 'POSReceipt' ? import('./POSReceipt') : import('./InvoiceTemplate'));
  const added = [];
  const head = document.head;
  const append = head.appendChild.bind(head);
  head.appendChild = (n) => { added.push(n.id); return append(n); };
  const box = document.createElement('div');
  document.body.appendChild(box);
  const root = createRoot(box);
  await act(async () => { root.render(<Paper {...props} invoice={LEGACY_INVOICE} businessProfile={LEGACY_SHOPS.registered} client={LEGACY_CLIENT} onClose={() => {}} />); });
  await act(async () => { root.unmount(); });
  head.appendChild = append;
  return added;
};

describe('the print rules that hide the rest of the page', () => {
  it('come with the full window, not with an inline preview', async () => {
    expect(await mounted({})).toContain('gst-invoice-print-css');
    expect(await mounted({ previewMode: true })).not.toContain('gst-invoice-print-css');
  });
  it('come with the receipt window, not with an inline receipt', async () => {
    expect(await mounted({}, 'POSReceipt')).toContain('pos-receipt-print-css');
    expect(await mounted({ bare: true }, 'POSReceipt')).not.toContain('pos-receipt-print-css');
  });
});
