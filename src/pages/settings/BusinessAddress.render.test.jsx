import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

/** Business → Address (approved address-01 to 05), as rendered. */
let profile = {};
vi.mock('../../lib/supabase', () => ({ supabase: {} }));
vi.mock('../../context/TenantContext', () => ({
  useTenant: () => ({
    currentTenantId: 'T1', businessProfile: profile,
    updateBusinessProfile: async () => ({ success: true }),
    saveShopAddress: async () => ({ success: true }), reloadBusinessProfile: async () => profile,
  }),
}));

globalThis.React = React;
const { default: BusinessDetailsCard } = await import('./BusinessAddress.jsx');
const { default: BusinessPanel } = await import('./BusinessPanel.jsx');
const text = (el) => renderToStaticMarkup(el).replace(/<[^>]+>/g, ' ').replace(/&quot;/g, '"').replace(/\s+/g, ' ');

const parts = {
  name: 'Test Shop', address: '14, 2nd Cross, Jayanagar, Near Ashoka Pillar, Bengaluru - 560041',
  address_line1: '14, 2nd Cross', address_area: 'Jayanagar', address_landmark: 'Near Ashoka Pillar',
  address_city: 'Bengaluru', address_pin: '560041', state: 'Karnataka',
};
const older = { name: 'Test Shop', address: '7 Old Road, Old Town', address_line1: null, address_area: null, address_landmark: null, address_city: null, address_pin: null, state: 'Karnataka' };

describe('read view (address-01)', () => {
  it('three lines, landmark on its own, and Edit address', () => {
    profile = parts;
    const t = text(<BusinessDetailsCard />);
    expect(t).toContain('14, 2nd Cross, Jayanagar Near Ashoka Pillar Bengaluru 560041, Karnataka');
    expect(t).toContain('Printed on every bill.');
    expect(t).toContain('Edit address');
    expect(t).not.toContain('Save address');
  });
  it('an older shop shows its line and "City and PIN code not added"', () => {
    profile = older;
    const t = text(<BusinessDetailsCard />);
    expect(t).toContain('7 Old Road, Old Town');
    expect(t).toContain('City and PIN code not added');
  });
});

describe('editing (address-02, 03)', () => {
  it('the five labels in setup order, State, and its own Save address / Cancel', () => {
    profile = parts;
    const h = renderToStaticMarkup(<BusinessDetailsCard startEditing />);
    const t = text(<BusinessDetailsCard startEditing />);
    const order = ['Building / shop no. and street', 'Area / locality', 'Landmark', 'City', 'PIN code', 'State'];
    let at = -1;
    for (const l of order) { const i = t.indexOf(l, at + 1); expect(i).toBeGreaterThan(at); at = i; }
    expect(t).toContain('Optional');
    expect(t).toContain('6 digits, numbers only.');
    expect(t).toContain('Decides CGST and SGST, or IGST.');
    expect(t).toContain('Only the address is saved here.');
    expect(t).toContain('Cancel');
    expect(t).toContain('Save address');
    expect(h).toContain('value="560041"');
    expect(h).toMatch(/<option value="Karnataka" selected="">/);
  });
  it('an older shop: the old line unchanged in the street line, the rest empty with e.g. placeholders, the prompt', () => {
    profile = older;
    const h = renderToStaticMarkup(<BusinessDetailsCard startEditing />);
    const t = text(<BusinessDetailsCard startEditing />);
    expect(t).toContain('Add City and PIN code.');
    expect(t).toContain('They are needed for e-way bills.');
    expect(h).toMatch(/<textarea[^>]*id="adr-line1"[^>]*>7 Old Road, Old Town<\/textarea>/);
    expect(h).toContain('placeholder="e.g. Bengaluru"');
    expect(h).toContain('placeholder="e.g. 560001"');
    expect(h).toMatch(/id="adr-city"[^>]*value=""/);
  });
});

describe('Business page', () => {
  it('a server with parts: the address row is the new one, no free-text box', () => {
    profile = parts;
    const h = renderToStaticMarkup(<BusinessPanel />);
    expect(h).not.toContain('aria-label="Business address"');
    expect(h).toContain('Edit address');
  });
  it('a server without parts (production today): the single field, as before', () => {
    profile = { name: 'Test Shop', address: 'One line' };
    const h = renderToStaticMarkup(<BusinessPanel />);
    expect(h).toContain('aria-label="Business address"');
    expect(h).not.toContain('Edit address');
  });
});

describe('what the footer says (address-04)', () => {
  it('field errors, a refusal, a dropped connection, nothing', async () => {
    const { addressFooterWords: w } = await import('../../lib/setupFlow');
    const { classifyWriteFailure } = await import('../../lib/writeOutcome');
    expect(w({ nErr: 2 })).toBe('Fix the 2 marked fields to save.');
    expect(w({ nErr: 1 })).toBe('Fix the marked field to save.');
    const refused = classifyWriteFailure({ message: 'Only the shop owner can change business details.', code: '42501' });
    expect(w({ failure: { kind: refused.kind } })).toBe('Not saved. Reason shown above.');
    const dropped = classifyWriteFailure(new TypeError('Failed to fetch'));
    expect(dropped.kind).toBe('UNCONFIRMED');
    expect(w({ failure: { kind: dropped.kind } })).toBe('Could not confirm the save. Check again');
    expect(w({ failure: { kind: dropped.kind } })).not.toMatch(/Not saved/);
    expect(w({})).toBe('Only the address is saved here. New bills and reprints show this address.');
  });
});
