import React, { act } from 'react';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { MemoryRouter, useLocation } from 'react-router-dom';
import { installMiniDom } from '../test/miniDom';

// "Forgot password?" on /register opens /login with the typed email in the router
// state. The history entry must not keep it: on a shared computer Back would show
// it to the next person, and a reload would jump to the reset form again.
vi.mock('../lib/supabase', () => ({ supabase: { auth: {}, from: () => ({}) } }));
vi.mock('../lib/offline/authGuard', () => ({
  isElectron: () => false, loadBootstrap: async () => null, isGraceValid: () => true,
  isSubscriptionActive: () => true, offlineDaysLeft: () => 7,
}));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: null, loading: false, login() {}, logout() {} }) }));

globalThis.React = React;
const { default: Login } = await import('./Login.jsx');

let at;
const Where = () => { at = useLocation(); return null; };
const all = (n, out = []) => { for (const c of n.childNodes || []) { if (c.nodeType === 1) { out.push(c); all(c, out); } } return out; };

let done;
afterEach(async () => { await done?.(); done = null; });
async function open(entry) {
  const { container, cleanup } = installMiniDom();
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  const { createRoot } = await import('react-dom/client');
  const root = createRoot(container);
  await act(async () => root.render(<MemoryRouter initialEntries={[entry]}><Login /><Where /></MemoryRouter>));
  done = async () => { await act(async () => root.unmount()); cleanup(); };
  const email = () => { const i = all(container).find((n) => /-email$/.test(n.getAttribute?.('id') || '')); return i?.[Object.keys(i).find((k) => k.startsWith('__reactProps'))].value; };
  return { text: () => container.textContent, email };
}

describe('what /register hands to /login', () => {
  it('opens the reset form with the email, then forgets both', async () => {
    const p = await open({ pathname: '/login', search: '?x=1', state: { mode: 'forgot', email: 'a@shop.test' } });
    expect(p.text()).toContain('Reset your password');
    expect(p.email()).toBe('a@shop.test');
    expect(at.state).toBeNull();
    expect(at.pathname + at.search).toBe('/login?x=1');
  });

  it('opened again without it, shows sign-in with no email', async () => {
    const p = await open('/login');
    expect(p.text()).toContain('Welcome back');
    expect(p.email()).toBe('');
  });

  it('forgets any other state too, such as where a signed-out visitor was going', async () => {
    const p = await open({ pathname: '/login', state: { from: { pathname: '/sales' } } });
    expect(p.text()).toContain('Welcome back');
    expect(at.state).toBeNull();
  });
});
