import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

// /register tells people to reset their password, so its sign-in form offers the way there.
const navigate = vi.fn();
vi.mock('react-router-dom', () => ({ useNavigate: () => navigate, Link: ({ children }) => children }));
vi.mock('../lib/supabase', () => ({ supabase: { auth: {} } }));

let dom; let root; let act;
beforeEach(async () => {
  dom = installMiniDom();
  globalThis.React = React;
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  ({ act } = await import('react'));
  navigate.mockClear();
});
afterEach(async () => { await act(async () => root?.unmount()); root = null; dom.cleanup(); });

const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.container, pred)[0];
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const button = (text) => find((n) => n.nodeName === 'BUTTON' && n.textContent === text);

async function open() {
  const { default: SaaSLogin } = await import('./SaaSLogin');
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  await act(async () => root.render(<SaaSLogin />));
}

describe('forgot password on the register page', () => {
  it('the sign-in form opens the reset form on /login, with the typed email', async () => {
    await open();
    await act(async () => props(find((n) => n.getAttribute?.('id') === 'reg-login-email')).onChange({ target: { value: 'a@shop.test' } }));
    const link = button('Forgot password?');
    expect(link).toBeTruthy();
    // A button that does not send the sign-in form it stands in.
    expect(props(link).type).toBe('button');
    await act(async () => props(link).onClick());
    expect(navigate).toHaveBeenCalledWith('/login', { state: { mode: 'forgot', email: 'a@shop.test' } });
  });

  it('is not on the sign-up form', async () => {
    await open();
    await act(async () => props(button('Create an account')).onClick());
    expect(button('Forgot password?')).toBeUndefined();
  });
});
