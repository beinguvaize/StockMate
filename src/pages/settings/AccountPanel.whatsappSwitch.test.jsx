import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter } from 'react-router-dom';

/** Settings, Account under the WhatsApp sign-in switch (lib/whatsappSignIn). */
const flag = vi.hoisted(() => ({ on: false }));
vi.mock('../../lib/whatsappSignIn', () => ({ get WHATSAPP_SIGN_IN_ON() { return flag.on; } }));
vi.mock('../../lib/supabase', () => ({ supabase: { auth: { getUser: async () => ({ data: {} }) } } }));
vi.mock('../../lib/askClient', () => ({ callAsk: async () => ({}), setAskEnabled: async () => ({}) }));
vi.mock('../../context/AuthContext', () => ({ useAuth: () => ({ currentUser: { name: 'Test Owner', email: 'owner@example.test', roles: ['OWNER'] }, logout() {}, isOwner: true }) }));
vi.mock('../../context/TenantContext', () => ({ useTenant: () => ({ currentTenant: { name: 'Test Shop' } }) }));

globalThis.React = React;
const { default: AccountPanel } = await import('./AccountPanel.jsx');
const text = (on) => {
  flag.on = on;
  return renderToStaticMarkup(<MemoryRouter><AccountPanel /></MemoryRouter>).replace(/<[^>]+>/g, ' ').replace(/\s+/g, ' ');
};

describe('Settings, Account and the WhatsApp sign-in switch', () => {
  it('on: the card and the subtitle as they were', () => {
    const t = text(true);
    for (const s of ['Your own login: name, password, WhatsApp sign-in and this session.', 'The code arrives on WhatsApp.', 'Current number', 'Send code']) expect(t).toContain(s);
  });

  it('off: no card, and the subtitle does not promise it', () => {
    const t = text(false);
    expect(t).toContain('Your own login: name, password and this session.');
    for (const s of ['WhatsApp', 'Send code', 'Current number', 'Mobile number']) expect(t).not.toContain(s);
  });

  it('off: the rest of the panel is unchanged', () => {
    const on = text(true);
    const card = on.slice(on.indexOf('WhatsApp sign-in Sign in with'), on.indexOf('Session Sign out'));
    expect(card).toContain('Send code');
    expect(text(false)).toBe(on.replace(card, '').replace(', password, WhatsApp sign-in and', ', password and'));
  });
});
