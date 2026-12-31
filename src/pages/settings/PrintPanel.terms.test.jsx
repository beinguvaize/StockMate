import React, { act } from 'react';
import { describe, it, expect, vi, beforeAll, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom';

/** Printing: the shop's terms can be read, changed and emptied here. */
const save = vi.fn(async () => ({ success: true }));
let profile;
vi.mock('../../lib/supabase', () => ({ supabase: {} }));
vi.mock('react-router-dom', () => ({ Link: ({ children }) => <a>{children}</a> }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 'T1', businessProfile: profile, updateBusinessProfile: save }) }));
vi.mock('../../components/invoice/POSReceipt', () => ({ default: ({ businessProfile }) => <div>{`preview:${businessProfile.invoice_terms}`}</div> }));

let root; let box; let PrintPanel; let createRoot;
beforeAll(async () => {
  installMiniDom();
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  globalThis.React = React;
  globalThis.localStorage ??= { getItem: () => null, setItem: () => {} };
  ({ createRoot } = await import('react-dom/client'));
  ({ default: PrintPanel } = await import('./PrintPanel.jsx'));
});
afterEach(async () => { await act(async () => root.unmount()); save.mockClear(); });
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const open = async (invoice_terms) => {
  profile = { invoice_terms, bill_settings: { paper_width: '58' } };
  box = document.createElement('div'); document.body.appendChild(box);
  root = createRoot(box);
  await act(async () => { root.render(<PrintPanel />); });
};
const area = () => walk(box, (n) => n.nodeName?.toUpperCase() === 'TEXTAREA')[0];
const type = (value) => act(async () => { props(area()).onChange({ target: { value } }); });
const press = (label) => act(async () => { props(walk(box, (n) => n.nodeName?.toUpperCase() === 'BUTTON' && n.textContent === label)[0]).onClick({}); });

describe('Printing: terms and conditions', () => {
  it('shows the saved terms, and the preview follows what is typed', async () => {
    await open('No returns.');
    expect(props(area()).value).toBe('No returns.');
    await type('Returns in 7 days.');
    expect(box.textContent).toContain('preview:Returns in 7 days.');
  });

  for (const button of ['Save design and text', 'Save changes']) {
    it(`"${button}" saves changed terms with the rest`, async () => {
      await open('No returns.');
      await type(' Returns in 7 days.\nWith the bill. ');
      await press(button);
      expect(save).toHaveBeenCalledTimes(1);
      expect(save.mock.calls[0][0]).toMatchObject({ invoice_terms: 'Returns in 7 days.\nWith the bill.', bill_settings: { paper_width: '58' } });
    });
  }

  it('says where the text prints', async () => {
    await open('No returns.');
    expect(box.textContent).toContain('Prints on the thermal receipt (first two lines) and on A4 invoices of some designs (first four lines).');
    expect(box.textContent).toContain("The phone's backup print leaves out terms lines in scripts it cannot draw, such as Malayalam. Write the terms in English to be sure they print.");
  });

  it('new terms from a profile refresh are shown; a refresh that brings the same ones keeps what is being typed', async () => {
    await open('No returns.');
    await type('Half typed');
    profile = { ...profile, bill_settings: { paper_width: '80' } };
    await act(async () => { root.render(<PrintPanel />); });
    expect(props(area()).value).toBe('Half typed');
    profile = { ...profile, invoice_terms: 'Changed on another device.' };
    await act(async () => { root.render(<PrintPanel />); });
    expect(props(area()).value).toBe('Changed on another device.');
    await press('Save design and text');
    expect(save.mock.calls[0][0]).not.toHaveProperty('invoice_terms');
  });

  it('terms can be emptied', async () => {
    await open('No returns.');
    await type('');
    await press('Save design and text');
    expect(save.mock.calls[0][0].invoice_terms).toBe('');
  });

  it('a save that did not touch the terms does not send them', async () => {
    await open('No returns.');
    await press('Save design and text');
    expect(save.mock.calls[0][0]).not.toHaveProperty('invoice_terms');
  });
});
