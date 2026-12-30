import React from 'react';
import { describe, it, expect } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import InvoiceTemplate from './InvoiceTemplate';
import { LEGACY_INVOICE, LEGACY_CLIENT, LEGACY_SHOPS } from './legacyPrint.cases';
import { INVOICE_MODEL_IDS, LEGACY_TEMPLATE_IDS } from '../../lib/printSettings';

/** A saved text that is not text is ignored; the invoice still prints. */
globalThis.React = React;

const print = (print_settings) => renderToStaticMarkup(
  <InvoiceTemplate previewMode invoice={LEGACY_INVOICE} businessProfile={{ ...LEGACY_SHOPS.registered, print_settings }} client={LEGACY_CLIENT} onClose={() => {}} />,
);
const KEYS = ['invTitle', 'invFooter', 'invTerms', 'signLabel'];
const NOT_TEXT = [{ a: 1 }, ['x', { b: 2 }], 7, true, null];

describe.each([...LEGACY_TEMPLATE_IDS, ...INVOICE_MODEL_IDS])('design %s', (invoiceTemplate) => {
  it('prints as if the odd text was never saved', () => {
    const plain = print({ invoiceTemplate });
    for (const bad of NOT_TEXT) {
      const docTexts = Object.fromEntries(KEYS.map((k) => [k, bad]));
      expect(print({ invoiceTemplate, docTexts })).toBe(plain);
      // Saved per document type: the older text still prints under it.
      const flat = { invFooter: 'Our footer' };
      expect(print({ invoiceTemplate, docTexts: flat, docTypes: { TAX_INVOICE: { docTexts } } }))
        .toBe(print({ invoiceTemplate, docTexts: flat, docTypes: { TAX_INVOICE: { docTexts: {} } } }));
    }
  });

  it('an emptied footer stays empty', () => {
    expect(print({ invoiceTemplate, docTexts: { invFooter: '' } })).not.toContain('Thank you for your business!');
  });
});
