/**
 * "The server did not answer" versus "the server said no".
 * ==========================================================================
 *
 * When the database stalls, the gateway in front of it answers by itself:
 * 504 "upstream request timeout", 502, 503. supabase-js hands that back as an
 * ordinary error, `{ message: 'upstream request timeout' }`, with no code, and
 * the screens read it like the server's own answer. During a five-minute
 * stall that turned into "This account is not set up yet", an empty "No
 * employees yet" and "Not saved" on a pay run the database had saved. A shop
 * owner read all of it as "I have no access to payroll".
 *
 * This file is the one rule for "the server could not be reached". It does not
 * change lib/writeOutcome's isTransportFailure, which also decides what the
 * offline sale queue does (frozen): it is used only to choose the words a
 * screen shows and whether a write may have gone through.
 */
import { isTransportFailure } from './writeOutcome.js';

/** The sentence for a read, or a write that was never sent, the server did not answer. */
export const UNREACHABLE_TEXT = "Couldn't reach the server. Nothing was changed. Try again.";

const GATEWAY_STATUS = new Set([502, 503, 504, 408, 429]);
// PostgREST could not reach the database or its pool timed out; the
// statement was cancelled by its time limit.
const STALL_CODES = new Set(['PGRST000', 'PGRST001', 'PGRST002', 'PGRST003', '57014']);
const GATEWAY_WORDS = /upstream request timeout|upstream connect error|bad gateway|gateway time-?out|service unavailable|no healthy upstream|timed out|timeout/i;

/**
 * True when the server (or the gateway in front of it) did not give its own
 * answer: no connection, a gateway 5xx, a stalled database, our own time limit.
 * A refusal the database gave (RLS, a check, a function's RAISE) is false.
 */
export function isServerUnreachable(err) {
  if (!err) return false;
  if (isTransportFailure(err)) return true;
  if (err.kind === 'connection') return true;            // lib/payRunClient
  if (err.reason === 'read_failed') return true;         // payroll-run could not read
  const status = Number(err.status);
  if (GATEWAY_STATUS.has(status)) return true;
  const code = String(err.code || '').toUpperCase();
  if (STALL_CODES.has(code)) return true;
  // A bare gateway body: supabase-js turns a non-JSON reply into { message: body }.
  if (!code && GATEWAY_WORDS.test(String(err.message || err))) return true;
  return false;
}

/** What a read that failed should say. Unreachable: the plain sentence; else the server's own words. */
export function readFailureText(err, { what = 'This' } = {}) {
  if (isServerUnreachable(err)) return UNREACHABLE_TEXT;
  const detail = String(err?.message || err || '').trim() || 'The server gave no reason.';
  return `${what} could not be loaded: ${detail}`;
}

/**
 * App.jsx: show "Couldn't reach the server" instead of the routes? Signed in,
 * and either who you are could not be read, or your shop could not be read
 * with no saved copy. Platform admins have no shop of their own.
 */
export function showServerUnreachable({ session, currentUser, profileUnreachable, tenantUnreachable, currentTenant }) {
  if (session && profileUnreachable && !currentUser) return true;
  const admin = currentUser?.roles?.includes?.('GLOBAL_ADMIN');
  return !!(currentUser && !admin && tenantUnreachable && !currentTenant);
}
