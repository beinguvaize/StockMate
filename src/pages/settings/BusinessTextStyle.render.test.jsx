import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';

/**
 * Business -> Text style is locked for anyone the server would refuse
 * (set_shop_setting: owner or a role with Settings edit, any plan).
 */
let canEdit = true;
vi.mock('../../lib/supabase', () => ({ supabase: {} }));
vi.mock('../../context/TenantContext', () => ({
  useTenant: () => ({
    currentTenantId: 'T1', businessProfile: { name: 'Test Shop' },
    updateBusinessProfile: async () => ({ success: true }),
  }),
}));
vi.mock('../../context/AuthContext', () => ({
  useAuth: () => ({ hasPermission: (m, a) => (m === 'settings' && a === 'edit' ? canEdit : true) }),
}));

globalThis.React = React;
const { default: BusinessPanel } = await import('./BusinessPanel.jsx');

const styleSelect = (html) => /<select[^>]*aria-label="Text style"[^>]*>/.exec(html)?.[0] || '';

describe('Text style control', () => {
  it('editable for the owner or a Settings-edit role', () => {
    canEdit = true;
    const html = renderToStaticMarkup(<BusinessPanel />);
    expect(styleSelect(html)).not.toMatch(/ disabled=""/);
    expect(html).toContain('How names are written');
  });
  it('locked, with the reason, for everyone else', () => {
    canEdit = false;
    const html = renderToStaticMarkup(<BusinessPanel />);
    expect(styleSelect(html)).toMatch(/ disabled=""/);
    expect(html).toContain('Only the shop owner can change this.');
  });
});
