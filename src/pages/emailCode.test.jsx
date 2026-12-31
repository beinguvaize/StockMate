import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/**
 * Sign-up with the 6-digit email code (approved picture of 30 Dec 2026), on
 * both sign-up pages, against a stand-in for Supabase's auth client. Its
 * errors have the shape auth-js 2.99 gives: { name, status, code, message }.
 */
const auth = { signUp: vi.fn(), signInWithPassword: vi.fn(), verifyOtp: vi.fn(), resend: vi.fn(), resetPasswordForEmail: vi.fn() };
vi.mock('../lib/supabase', () => ({ supabase: { auth } }));
vi.mock('../lib/whatsappSignIn', () => ({ WHATSAPP_SIGN_IN_ON: false }));
vi.mock('../lib/offline/authGuard', () => ({
  isElectron: () => false, loadBootstrap: async () => null, isGraceValid: () => true,
  isSubscriptionActive: () => true, offlineDaysLeft: () => 7,
}));
// Login signs in through AuthContext (which passes the code on: see
// AuthContext.offLogin.test.jsx); the register page asks Supabase itself.
const login = async (email, password) => {
  const { error } = await auth.signInWithPassword({ email, password });
  return error ? { success: false, error: error.message, code: error.code } : { success: true };
};
vi.mock('../context/AuthContext', () => ({ useAuth: () => ({ currentUser: null, loading: false, login, logout: () => {} }) }));

globalThis.React = React;

const refusal = (code, status, message) => Object.assign(new Error(message), { name: 'AuthApiError', code, status });
const NO_INTERNET = Object.assign(new Error('Load failed'), { name: 'AuthRetryableFetchError', status: 0 });
const WRONG = refusal('otp_expired', 403, 'Token has expired or is invalid');
const GAP = refusal('over_email_send_rate_limit', 429, 'For security purposes, you can only request this after 35 seconds.');
const HOURLY = refusal('over_email_send_rate_limit', 429, 'email rate limit exceeded');
const UNCONFIRMED = refusal('email_not_confirmed', 400, 'Email not confirmed');
const no = (error) => ({ data: { user: null, session: null }, error });

const EMAIL = 'new.owner@example.test';
const NEW = { data: { user: { id: 'u1', identities: [{ id: 'i1' }] }, session: null }, error: null };
const SESSION = { data: { user: { id: 'u1' }, session: { access_token: 'a' } }, error: null };

let dom; let root; let act;
const seen = {};
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.document.body, pred)[0];
const text = () => dom.document.body.textContent;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const button = (t) => find((n) => n.nodeName === 'BUTTON' && n.textContent.trim() === t);
const byId = (id) => find((n) => n.getAttribute?.('id') === id);
const box = () => find((n) => n.getAttribute?.('aria-label') === '6-digit code');
const role = (r) => walk(dom.document.body, (n) => n.getAttribute?.('role') === r).map((n) => n.textContent).join('|');
const ev = (more) => ({ preventDefault: vi.fn(), stopPropagation() {}, ...more });
const click = (t) => act(async () => { await props(button(t)).onClick(ev()); });
const change = (el, value) => act(async () => { props(el).onChange({ target: { value } }); });
const submit = () => act(async () => { await props(find((n) => n.nodeName === 'FORM')).onSubmit(ev()); });
const pass = (ms) => act(async () => { await vi.advanceTimersByTimeAsync(ms); });
const redBoxes = () => walk(dom.document.body, (n) => /shadow-\[inset_0_0_0_1\.5px_var\(--color-bad\)\]/.test(n.getAttribute?.('class') || '')).length;

const PAGES = {
  'Login (/login)': {
    load: () => import('./Login.jsx'), path: '/login', signUp: 'signup', signIn: 'login', openSignUp: 'Create an account',
  },
  'SaaSLogin (/register)': {
    load: () => import('./SaaSLogin.jsx'), path: '/register', signUp: 'reg', signIn: 'reg-login', openSignUp: 'Create an account',
  },
};

beforeEach(async () => {
  vi.useFakeTimers();
  dom = installMiniDom();
  ({ act } = await import('react'));
  for (const f of Object.values(auth)) f.mockReset();
  auth.resend.mockResolvedValue(no(null));
  vi.spyOn(console, 'error').mockImplementation(() => {});
});
afterEach(async () => {
  await act(async () => root?.unmount());
  root = null;
  dom.cleanup();
  vi.useRealTimers();
  vi.restoreAllMocks();
});

const open = async (page, state) => {
  const { createRoot } = await import('react-dom/client');
  const { MemoryRouter, useLocation } = await import('react-router-dom');
  const { default: Page } = await page.load();
  const Where = () => { const at = useLocation(); React.useEffect(() => { seen.at = at; }); return null; };
  root = createRoot(dom.container);
  await act(async () => {
    root.render(<MemoryRouter initialEntries={[{ pathname: page.path, state }]}><Where /><Page /></MemoryRouter>);
  });
};

describe.each(Object.entries(PAGES))('%s', (_name, page) => {
  const showSignUp = async () => { if (!byId(`${page.signUp}-name`)) await click(page.openSignUp); };
  const signUp = async (answer) => {
    auth.signUp.mockResolvedValue(answer);
    await open(page);
    await showSignUp();
    await change(byId(`${page.signUp}-name`), 'New Owner');
    await change(byId(`${page.signUp}-email`), EMAIL);
    await change(byId(`${page.signUp}-password`), 'a-long-password');
    await change(byId(`${page.signUp}-confirm`), 'a-long-password');
    await submit();
  };
  const signIn = async (answer) => {
    auth.signInWithPassword.mockResolvedValue(answer);
    await open(page);
    if (!byId(`${page.signIn}-email`)) await click('Sign in');
    await change(byId(`${page.signIn}-email`), EMAIL);
    await change(byId(`${page.signIn}-password`), 'a-long-password');
    await submit();
  };

  describe('signing up', () => {
    it('switch off (a session comes back): straight into shop setup, no code', async () => {
      await signUp(SESSION);
      expect(seen.at.pathname).toBe('/welcome');
      expect(box()).toBeUndefined();
      expect(auth.signUp).toHaveBeenCalledWith({ email: EMAIL, password: 'a-long-password', options: { data: { full_name: 'New Owner' } } });
    });

    it('switch on (no session): the code screen as drawn, box focused', async () => {
      await signUp(NEW);
      expect(seen.at.pathname).toBe(page.path);
      expect(text()).toContain('Check your email');
      expect(text()).toContain(`Enter the 6-digit code for ${EMAIL}`);
      expect(text()).toContain('No email? Look in spam.');
      expect(text()).toContain('If this email is new, we sent a code.Already have an account? Sign in or Forgot password');
      expect(text()).toContain('Send again in 60s');
      expect(text()).not.toMatch(/confirmation link/i);
      expect(box().getAttribute('autocomplete') ?? box().getAttribute('autoComplete')).toBe('one-time-code');
      expect(box().getAttribute('inputmode') ?? box().getAttribute('inputMode')).toBe('numeric');
      expect(dom.document.activeElement).toBe(box());
    });

    it('switch on, an address that has an account shows exactly the same screen', async () => {
      await signUp(NEW);
      const fresh = text();
      for (const answer of [
        { data: { user: { id: 'x', identities: [] }, session: null }, error: null },
        no(GAP),
      ]) {
        await act(async () => root.unmount());
        await signUp(answer);
        expect(text()).toBe(fresh);
      }
    });

    it('switch off, an address that has an account: stays on the form, promises no code, keeps what was typed', async () => {
      for (const err of [
        refusal('user_already_exists', 422, 'User already registered'),
        refusal('email_exists', 422, 'A user with this email address has already been registered'),
        refusal(undefined, 400, 'User already registered'),
      ]) {
        await signUp(no(err));
        expect(seen.at.pathname).toBe(page.path);
        expect(box()).toBeUndefined();
        expect(role('alert')).toBe('Could not create an account with this email. If you already have one, sign in or reset your password.');
        expect(text()).not.toMatch(/sent|check your email/i);
        expect(auth.resend).not.toHaveBeenCalled();
        const typed = { name: 'New Owner', email: EMAIL, password: 'a-long-password', confirm: 'a-long-password' };
        for (const [f, v] of Object.entries(typed)) expect(props(byId(`${page.signUp}-${f}`)).value).toBe(v);
        // The password is not what is wrong: its boxes stay plain.
        for (const f of ['password', 'confirm']) expect(byId(`${page.signUp}-${f}`).getAttribute('aria-invalid')).toBeNull();
        await click('Sign in');
        expect(byId(`${page.signIn}-email`)).toBeTruthy();
        await act(async () => root.unmount());
      }
    });

    it('too many tries, no internet and an unknown error stay on the form in plain words, logged', async () => {
      const cases = [
        [HOURLY, 'Too many tries. Wait a little and try again.'],
        [NO_INTERNET, 'Could not reach the server. Check your internet and try again.'],
        [refusal('unexpected_failure', 500, 'Database error saving new user'), 'Could not create the account. Try again in a little while.'],
      ];
      for (const [err, words] of cases) {
        console.error.mockClear();
        await signUp(no(err));
        expect(box()).toBeUndefined();
        expect(role('alert')).toBe(words);
        expect(text()).not.toContain(err.message);
        expect(console.error.mock.calls.flat()).toContain(err);
        await act(async () => root.unmount());
      }
    });
  });

  describe('the code', () => {
    it('is checked on the sixth digit; "Verifying…" stays until the app moves on', async () => {
      let answer;
      auth.verifyOtp.mockReturnValue(new Promise((r) => { answer = r; }));
      await signUp(NEW);
      await change(box(), '48291');
      expect(auth.verifyOtp).not.toHaveBeenCalled();
      await change(box(), '482917');
      expect(auth.verifyOtp).toHaveBeenCalledWith({ email: EMAIL, token: '482917', type: 'email' });
      expect(props(button('Verifying…')).disabled).toBe(true);
      expect(props(button('Change email')).disabled).toBe(true);
      await submit();                       // Enter while it is being checked
      expect(auth.verifyOtp).toHaveBeenCalledTimes(1);
      await act(async () => answer(SESSION));
      expect(button('Verifying…')).toBeTruthy();
      expect(text()).not.toMatch(/success|verified/i);
    });

    it('typed or pasted with spaces and words: only the six digits count', async () => {
      auth.verifyOtp.mockResolvedValue(no(NO_INTERNET));
      await signUp(NEW);
      await change(box(), '4a8-2');
      expect(props(box()).value).toBe('482');
      for (const [pasted, token] of [['482 917', '482917'], ['Your 2026 code is 553201.', '553201'], ['12345678', '123456']]) {
        const e = ev({ clipboardData: { getData: () => pasted } });
        await act(async () => { props(box()).onPaste(e); });
        expect(e.preventDefault).toHaveBeenCalled();
        expect(auth.verifyOtp).toHaveBeenLastCalledWith({ email: EMAIL, token, type: 'email' });
      }
    });

    it('wrong or expired: boxes cleared, red, said aloud, focus back', async () => {
      auth.verifyOtp.mockResolvedValue(no(WRONG));
      await signUp(NEW);
      dom.document.activeElement = null;
      await change(box(), '111111');
      expect(role('alert')).toBe('Code is wrong or expired');
      expect(props(box()).value).toBe('');
      expect(box().getAttribute('aria-invalid')).toBe('true');
      expect(redBoxes()).toBeGreaterThan(0);
      expect(dom.document.activeElement).toBe(box());
      expect(console.error.mock.calls.flat()).toContain(WRONG);
      await change(box(), '2');             // typing again clears it
      expect(role('alert')).toBe('');
      expect(redBoxes()).toBe(0);
    });

    it('no internet: the digits stay and Verify tries them again', async () => {
      auth.verifyOtp.mockResolvedValue(no(NO_INTERNET));
      await signUp(NEW);
      await change(box(), '482917');
      expect(role('alert')).toBe('Could not check the code. Check your internet and try again.');
      expect(props(box()).value).toBe('482917');
      await submit();
      expect(auth.verifyOtp).toHaveBeenCalledTimes(2);
    });

    it('too many tries, an unknown error and a thrown error: plain words, digits stay, logged', async () => {
      await signUp(NEW);
      auth.verifyOtp.mockResolvedValueOnce(no(refusal('over_request_rate_limit', 429, 'Request rate limit reached')));
      await change(box(), '482917');
      expect(role('status')).toBe('Too many tries. Wait a little and try again.');
      const odd = refusal('unexpected_failure', 500, 'pq: something');
      auth.verifyOtp.mockResolvedValueOnce(no(odd));
      await submit();
      expect(role('alert')).toBe('Could not check the code. Try again in a little while.');
      expect(console.error.mock.calls.flat()).toContain(odd);
      auth.verifyOtp.mockRejectedValueOnce(new Error('boom'));
      await submit();
      expect(role('alert')).toBe('Could not check the code. Try again in a little while.');
      expect(props(box()).value).toBe('482917');
    });

    it('Verify with too few digits asks for six and calls nothing', async () => {
      await signUp(NEW);
      await change(box(), '48');
      await submit();
      expect(role('alert')).toBe('Enter the 6-digit code.');
      expect(auth.verifyOtp).not.toHaveBeenCalled();
    });
  });

  describe('Send again', () => {
    it('opens after 60 s, sends one, says so and counts again; the countdown is not announced', async () => {
      await signUp(NEW);
      await pass(15000);
      expect(text()).toContain('Send again in 45s');
      expect(role('status') + role('alert')).not.toMatch(/Send again/);
      expect(button('Send again')).toBeUndefined();
      await pass(45000);
      await click('Send again');
      expect(auth.resend).toHaveBeenCalledTimes(1);
      expect(auth.resend).toHaveBeenCalledWith({ type: 'signup', email: EMAIL });
      expect(role('status')).toBe('New code sent');
      expect(text()).toContain('Send again in 60s');
    });

    it('refused for too many: plain words, counts again', async () => {
      auth.resend.mockResolvedValue(no(HOURLY));
      await signUp(NEW);
      await pass(60000);
      await click('Send again');
      expect(role('status')).toBe('Too many tries. Wait a little and try again.');
      expect(text()).toContain('Send again in 60s');
    });

    it('no internet: says so and can be pressed again at once', async () => {
      auth.resend.mockResolvedValue(no(NO_INTERNET));
      await signUp(NEW);
      await pass(60000);
      await click('Send again');
      expect(role('alert')).toBe('Could not send a new code. Check your internet and try again.');
      expect(button('Send again')).toBeTruthy();
    });
  });

  describe('leaving the code screen', () => {
    it('Change email: back to the sign-up form, name and email still there', async () => {
      await signUp(NEW);
      await click('Change email');
      expect(props(byId(`${page.signUp}-name`)).value).toBe('New Owner');
      expect(props(byId(`${page.signUp}-email`)).value).toBe(EMAIL);
      expect(dom.document.activeElement).toBe(byId(`${page.signUp}-email`));
    });

    it('Sign in: the sign-in form with the email filled', async () => {
      await signUp(NEW);
      await click('Sign in');
      expect(props(byId(`${page.signIn}-email`)).value).toBe(EMAIL);
    });

    it('Forgot password: the reset form on /login with the email filled', async () => {
      await signUp(NEW);
      await click('Forgot password');
      expect(seen.at.pathname).toBe('/login');
      if (page.path !== '/login') {
        const state = seen.at.state;
        await act(async () => root.unmount());
        await open(PAGES['Login (/login)'], state);
      }
      expect(props(byId('forgot-email')).value).toBe(EMAIL);
    });
  });

  describe('signing in with an email that was never confirmed', () => {
    it('sends a new code and opens the code screen, without the sign-up line', async () => {
      await signIn(no(UNCONFIRMED));
      expect(auth.resend).toHaveBeenCalledWith({ type: 'signup', email: EMAIL });
      expect(text()).toContain('Confirm your email first. We sent a new code.');
      expect(text()).toContain(`Enter the 6-digit code for ${EMAIL}`);
      expect(text()).toContain('Send again in 60s');
      expect(text()).not.toContain('If this email is new');
      await click('Change email');
      expect(props(byId(`${page.signIn}-email`)).value).toBe(EMAIL);
      expect(dom.document.activeElement).toBe(byId(`${page.signIn}-email`));
    });

    it('while the new code is being sent the button is busy', async () => {
      let sent;
      auth.resend.mockReturnValue(new Promise((r) => { sent = r; }));
      await signIn(no(refusal('invalid_credentials', 400, 'Invalid login credentials')));
      auth.signInWithPassword.mockResolvedValue(no(UNCONFIRMED));
      await act(async () => { props(find((n) => n.nodeName === 'FORM')).onSubmit(ev()); }); // not awaited: it waits for the mail
      expect(props(button('Sign in')).disabled).toBe(true);
      await act(async () => sent(no(null)));
      expect(box()).toBeTruthy();
    });

    it('a code went out less than a minute ago: use that one', async () => {
      auth.resend.mockResolvedValue(no(GAP));
      await signIn(no(UNCONFIRMED));
      expect(text()).toContain('Confirm your email first. Use the code we already sent.');
      expect(text()).toContain('Send again in 35s');
    });

    it('no code could be sent: never claims one was', async () => {
      auth.resend.mockResolvedValue(no(HOURLY));
      await signIn(no(UNCONFIRMED));
      expect(text()).toContain('Confirm your email first. Too many tries. Wait a little and try again.');
      expect(text()).not.toMatch(/We sent|already sent/);
    });

    it('a wrong password stays on the form and sends nothing', async () => {
      await signIn(no(refusal('invalid_credentials', 400, 'Invalid login credentials')));
      expect(box()).toBeUndefined();
      expect(role('alert')).toBe('Invalid login credentials');
      expect(auth.resend).not.toHaveBeenCalled();
    });
  });
});
