import { supabase } from './supabase';
import { isRetryableAuthFailure } from './serverReach';

/**
 * Sign-up with a 6-digit code from the confirmation email.
 *
 * Works with Supabase's "Confirm email" switch off (signUp returns a session,
 * no code is asked for) and on (no session until the code is checked).
 *
 * Every function returns what the screen should show, never a raw server
 * message; the real reason goes to the console.
 */

export const CODE_LENGTH = 6;
/** Supabase sends one address at most one mail in this many seconds. */
export const RESEND_GAP = 60;

export const WRONG_CODE = 'Code is wrong or expired';
export const CODE_SENT = 'New code sent';
export const EMAIL_TAKEN = 'Could not create an account with this email. If you already have one, sign in or reset your password.';
export const TOO_MANY = 'Too many tries. Wait a little and try again.';

const RATE_CODES = new Set(['over_email_send_rate_limit', 'over_request_rate_limit']);
const isRateLimited = (err) => RATE_CODES.has(err?.code) || Number(err?.status) === 429;

/**
 * Two refusals share one code: the 60 seconds between two mails to one
 * address ("you can only request this after 35 seconds"), which means a code
 * is already on its way, and the project's hourly limit ("email rate limit
 * exceeded"), which does not. Seconds left for the first, 0 for anything else.
 */
const gapLeft = (err) => {
  if (err?.code !== 'over_email_send_rate_limit' || /limit exceeded/i.test(err.message || '')) return 0;
  return Number(/after (\d+) seconds?/i.exec(err.message || '')?.[1]) || RESEND_GAP;
};

/** Sign-in refused because the email was never confirmed. */
export const isUnconfirmed = (err) =>
  err?.code === 'email_not_confirmed' || (!err?.code && /email not confirmed/i.test(err?.message || ''));

const ask = async (what, call) => {
  let res;
  try {
    res = await call();
  } catch (err) {
    res = { data: null, error: err };
  }
  if (res?.error) console.error(`[email-code] ${what} failed:`, res.error);
  return res || {};
};

/**
 * Creates the account. One of:
 *   { session: true }  signed in already (the switch is off)
 *   { wait }           open the code screen, "Send again" after `wait` seconds:
 *                      always the full gap, the same for every address
 *   { error }          stay on the form and say this
 *
 * An address that already has an account: with the switch on Supabase answers
 * with a made-up user, and the code screen opens like for any other address.
 * With it off Supabase refuses (user_already_exists) and never sends a mail,
 * so no code may be promised: stay on the form.
 */
export async function signUpWithCode({ email, password, name }) {
  const { data, error } = await ask('sign-up', () => supabase.auth.signUp({
    email, password, options: { data: { full_name: name } },
  }));
  if (!error) return data?.session ? { session: true } : { wait: RESEND_GAP };
  if (error.code === 'user_already_exists' || error.code === 'email_exists'
    || (!error.code && /already registered/i.test(error.message || ''))) return { error: EMAIL_TAKEN };
  // Signed up a moment ago, went back and sent the same address again.
  if (gapLeft(error)) return { wait: RESEND_GAP };
  if (isRateLimited(error)) return { error: TOO_MANY };
  if (isRetryableAuthFailure(error)) return { error: 'Could not reach the server. Check your internet and try again.' };
  if (error.code === 'weak_password' || error.name === 'AuthWeakPasswordError') {
    return { error: 'This password is too easy to guess. Choose a longer password with letters and numbers.' };
  }
  if (error.code === 'email_address_invalid') return { error: 'This email address cannot be used. Check it and try again.' };
  return { error: 'Could not create the account. Try again in a little while.' };
}

/** { ok }, { wrong } or { error }: the digits stay for an error, not for a wrong code. */
export async function verifyEmailCode(email, token) {
  const { data, error } = await ask('checking the code', () => supabase.auth.verifyOtp({ email, token, type: 'email' }));
  if (!error && data?.session) return { ok: true };
  if (!error) console.error('[email-code] the code was accepted but no session came back');
  else if (error.code === 'otp_expired' || (!error.code && /expired or is invalid/i.test(error.message || ''))) return { wrong: true };
  else if (isRateLimited(error)) return { error: TOO_MANY, limited: true };
  else if (isRetryableAuthFailure(error)) return { error: 'Could not check the code. Check your internet and try again.' };
  return { error: 'Could not check the code. Try again in a little while.' };
}

/** { sent, wait }, or { error, wait } with `left` when the last code is under a minute old. */
export async function resendEmailCode(email) {
  const { error } = await ask('sending a new code', () => supabase.auth.resend({ type: 'signup', email }));
  if (!error) return { sent: true, wait: RESEND_GAP };
  const left = gapLeft(error);
  if (left || isRateLimited(error)) return { error: TOO_MANY, limited: true, left, wait: left || RESEND_GAP };
  if (isRetryableAuthFailure(error)) return { error: 'Could not send a new code. Check your internet and try again.', wait: 0 };
  return { error: 'Could not send a new code. Try again in a little while.', wait: 0 };
}

/** Email and password were right but the email is not confirmed: { note, wait } for the code screen. */
export async function codeForSignIn(email) {
  const res = await resendEmailCode(email);
  const then = res.sent ? 'We sent a new code.' : res.left ? 'Use the code we already sent.' : res.error;
  return { note: `Confirm your email first. ${then}`, wait: res.wait };
}
