import React, { act } from 'react';
import { describe, it, expect, vi, afterEach } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { MemoryRouter } from 'react-router-dom';
import { installMiniDom } from '../test/miniDom';

/** The one switch for "Sign in with WhatsApp": off until a sender exists. */
const flag = vi.hoisted(() => ({ on: false }));
vi.mock('../lib/whatsappSignIn', () => ({ get WHATSAPP_SIGN_IN_ON() { return flag.on; } }));
vi.mock('../lib/supabase', () => ({ supabase: { auth: {}, from: () => ({}) } }));
vi.mock('../lib/offline/authGuard', () => ({
  isElectron: () => false, loadBootstrap: async () => null, isGraceValid: () => true,
  isSubscriptionActive: () => true, offlineDaysLeft: () => 7,
}));
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: null, loading: false, login() {}, logout() {} }) }));

globalThis.React = React;
const { default: Login } = await import('./Login.jsx');
const page = () => <MemoryRouter><Login /></MemoryRouter>;
const html = (on) => { flag.on = on; return renderToStaticMarkup(page()); };

const all = (n, out = []) => { for (const c of n.childNodes || []) { if (c.nodeType === 1) { out.push(c); all(c, out); } } return out; };
const props = (n) => n[Object.keys(n).find((k) => k.startsWith('__reactProps'))];

let done;
afterEach(async () => { await done?.(); done = null; flag.on = false; });
async function open(on) {
  flag.on = on;
  const { container, cleanup } = installMiniDom();
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  const { createRoot } = await import('react-dom/client');
  const root = createRoot(container);
  await act(async () => root.render(page()));
  done = async () => { await act(async () => root.unmount()); cleanup(); };
  const press = (words) => act(async () => props(all(container).find((n) => n.nodeName.toLowerCase() === 'button' && n.textContent.includes(words))).onClick());
  return { press, text: () => container.textContent, redraw: () => act(async () => root.render(page())) };
}

describe('the WhatsApp sign-in switch', () => {
  it('is off', async () => {
    expect((await vi.importActual('../lib/whatsappSignIn')).WHATSAPP_SIGN_IN_ON).toBe(false);
  });

  it('off: no WhatsApp button, and nothing else on the page differs', () => {
    const off = html(false);
    const on = html(true);
    expect(off).not.toContain('WhatsApp');
    const button = on.match(/<button(?:(?!<\/button>).)*Sign in with WhatsApp<\/button>/)[0];
    expect(off).toBe(on.replace(button, ''));
    for (const s of ['Welcome back', 'type="email"', 'type="password"', 'Forgot password?', '>Sign in</button>', 'Continue with Google']) expect(off).toContain(s);
  });

  it('on: the button opens the WhatsApp form', async () => {
    const p = await open(true);
    await p.press('Sign in with WhatsApp');
    expect(p.text()).toContain('We will send a code to your WhatsApp.');
    expect(p.text()).toContain('Send code');
  });

  it('off: the WhatsApp form is not drawn, whatever the page was on', async () => {
    const p = await open(true);
    await p.press('Sign in with WhatsApp');
    flag.on = false;
    await p.redraw();
    expect(p.text()).not.toContain('WhatsApp');
    expect(p.text()).not.toContain('Send code');
    expect(p.text()).toContain('Welcome back');
  });
});
