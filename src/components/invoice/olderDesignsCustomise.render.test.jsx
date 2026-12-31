import React from 'react';
import { describe, it, expect } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import InvoiceTemplate from './InvoiceTemplate';
import { LEGACY_INVOICE, LEGACY_CLIENT, LEGACY_SHOPS } from './legacyPrint.cases';
import { LEGACY_TEMPLATE_IDS, formValuesFor, withDocTypeSaved, docTypeKeyFor, lockedOptsFor } from '../../lib/printSettings';

/**
 * The older A4 designs print what the shop saved on Customise. They used to
 * read only the old flat keys, so a shop on Classic could change the terms
 * there, see them in the preview, and still print the old ones.
 */
globalThis.React = React;

const REG = LEGACY_SHOPS.registered;
const COMPOSITION = { ...REG, gst_registration_type: 'COMPOSITION' };
const render = (biz, props = {}) => renderToStaticMarkup(
  <InvoiceTemplate previewMode invoice={LEGACY_INVOICE} businessProfile={biz} client={LEGACY_CLIENT} onClose={() => {}} {...props} />,
);

/** The flat settings a shop may hold from before the Customise page. */
const flat = (design) => ({
  invoiceTemplate: design, invAccent: '#166534',
  invOpts: { bank: false, hsn: false }, docTexts: { invFooter: 'Old flat footer', invTerms: 'Old flat terms.' },
});

/** As Customise saves it: the whole form, with these changes made. */
const customised = (prefs, key, { opts = {}, texts = {}, accent } = {}) => {
  const f = formValuesFor(prefs, key);
  return withDocTypeSaved(prefs, key, {
    ...f, invAccent: accent || f.invAccent, invOpts: { ...f.invOpts, ...opts }, docTexts: { ...f.docTexts, ...texts },
  });
};

describe.each(LEGACY_TEMPLATE_IDS)('older design %s', (design) => {
  it('prints exactly what the Customise preview showed', () => {
    for (const shop of [REG, COMPOSITION]) {
      const key = docTypeKeyFor(shop);
      const prefs = customised(flat(design), key, {
        opts: { bank: true, words: false, upiQr: false, phone: false },
        texts: { invFooter: 'New footer', invTerms: 'New terms.' }, accent: '#b91c1c',
      });
      const form = formValuesFor(prefs, key);
      const preview = render({ ...shop, print_settings: flat(design) }, {
        themeOverride: form.invoiceTemplate, textsOverride: form.docTexts, accentOverride: form.invAccent,
        optsOverride: { ...form.invOpts, ...lockedOptsFor(key) },
      });
      const printed = render({ ...shop, print_settings: prefs });
      expect(printed).toBe(preview);
      expect(printed).not.toBe(render({ ...shop, print_settings: flat(design) }));
    }
  });

  it('a save for another document type leaves this print alone', () => {
    const before = render({ ...REG, print_settings: flat(design) });
    const prefs = customised(flat(design), 'BILL_OF_SUPPLY', { opts: { bank: true }, texts: { invFooter: 'Supply footer' } });
    expect(render({ ...REG, print_settings: prefs })).toBe(before);
  });

  it('with no Customise save the old flat keys still decide', () => {
    const plain = render({ ...REG, print_settings: flat(design) });
    const asBefore = render({ ...REG, print_settings: { invoiceTemplate: design } }, {
      textsOverride: flat(design).docTexts, optsOverride: flat(design).invOpts, accentOverride: '#166534',
    });
    expect(plain).toBe(asBefore);
    expect(plain).not.toContain('Test Bank');
  });
});

it('a shop with only the same-browser copy, or odd stored values, still prints', () => {
  const odd = { invoiceTemplate: 'classic', docTypes: { TAX_INVOICE: 'x' }, invOpts: [], docTexts: null };
  expect(render({ ...REG, print_settings: odd })).toBe(render({ ...REG, print_settings: { invoiceTemplate: 'classic' } }));
});
