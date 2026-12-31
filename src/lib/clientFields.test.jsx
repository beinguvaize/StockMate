import React from 'react';
import { describe, it, expect, vi, beforeEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { PARTY_COLUMNS, resolveHeaders } from './importSheet';

/** Nothing is sent: the server function is a stub that records what it was given. */
const invoke = vi.fn(async () => ({ data: { channel: 'sms' } }));
vi.mock('./supabase', () => ({ supabase: { functions: { invoke: (...a) => invoke(...a) } } }));
vi.mock('react-dom', async (orig) => ({ ...(await orig()), createPortal: (el) => el }));
globalThis.React = React;
const { sendPaymentReminder } = await import('./reminders');
const { default: POSReceipt } = await import('../components/invoice/POSReceipt');

const INV = { invoice_number: 'INV-1', invoice_date: '2026-12-10', items: [{ name: 'A', qty: 1, rate: 100 }], grand_total: 100 };
beforeEach(() => invoke.mockClear());

describe('the payment reminder goes to the client\'s number', () => {
  const to = async (client, invoice = INV) => {
    const res = await sendPaymentReminder(invoice, client, { name: 'Shop' });
    return res.ok ? invoke.mock.calls.at(-1)[1].body.to : res.error;
  };
  it('the phone, not the contact person', async () => {
    expect(await to({ contact: 'Ravi Kumar', phone: '9000000001' })).toBe('9000000001');
    expect(await to({ phone: '9000000001' })).toBe('9000000001');
  });
  it('an old row with the number in contact', async () => {
    expect(await to({ contact: '9000000002' })).toBe('9000000002');
  });
  it('a name only: the bill\'s own number, else it says there is none', async () => {
    expect(await to({ contact: 'Ravi Kumar' }, { ...INV, client_phone: '9000000003' })).toBe('9000000003');
    invoke.mockClear();
    expect(await to({ contact: 'Counter 2' })).toBe('Client has no phone number');
    expect(invoke).not.toHaveBeenCalled();
  });
});

describe('the till receipt prints the buyer\'s GSTIN', () => {
  const receipt = (client) => renderToStaticMarkup(<POSReceipt bare invoice={INV} businessProfile={{ name: 'Shop' }} client={client} onClose={() => {}} />);
  it('from gstin, or gst_no on an old row', () => {
    expect(receipt({ name: 'B', gstin: '32AAAAA0000A1Z5' })).toContain('32AAAAA0000A1Z5');
    expect(receipt({ name: 'B', gst_no: '29BBBBB0000B1Z5' })).toContain('29BBBBB0000B1Z5');
  });
});

describe('a client sheet from another billing app', () => {
  // The import screen's own two columns (pages/ImportData CLIENT_COLS).
  const labels = [{ key: 'name', label: 'Name' }, { key: 'gstin', label: 'GSTIN' }];
  it.each(['GSTIN', 'GST No', 'GST Number', 'GSTIN/UIN'])('"%s" is the GSTIN column', (header) => {
    expect(resolveHeaders(['Party Name', header], PARTY_COLUMNS, labels).headerToKey[header]).toBe('gstin');
  });
});
