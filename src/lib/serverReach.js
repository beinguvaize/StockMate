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
import { isTransportFailure, classifyWriteFailure } from './writeOutcome.js';

/** The sentence for a read, or a write that was never sent, the server did not answer. */
export const UNREACHABLE_TEXT = "Couldn't reach the server. Nothing was changed. Try again.";

const GATEWAY_STATUS = new Set([502, 503, 504, 408, 429]);
// PostgREST could not reach the database or its pool timed out; the
// statement was cancelled by its time limit.
const STALL_CODES = new Set(['PGRST000', 'PGRST001', 'PGRST002', 'PGRST003', '57014']);
const GATEWAY_WORDS = /upstream request timeout|upstream connect error|bad gateway|gateway time-?out|service unavailable|no healthy upstream|timed out|timeout|error code: 5\d\d/i;
// The same by its shape: any web page, or a status line ("521: Web server is down").
const GATEWAY_PAGE = /^\s*(<|5\d\d(:|\s+(service|bad|gateway|internal|web|origin|connection)\b))/i;
const fromGateway = (words) => GATEWAY_WORDS.test(words) || GATEWAY_PAGE.test(words);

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
  if (!code && status >= 500) return true;               // Cloudflare 520/524 and the like
  if (STALL_CODES.has(code)) return true;
  // A bare gateway body: supabase-js turns a non-JSON reply into { message: body }.
  if (!code && fromGateway(String(err.message || err))) return true;
  return false;
}

/** What a read that failed should say. Unreachable: the plain sentence; else the server's own words. */
export function readFailureText(err, { what = 'This' } = {}) {
  if (isServerUnreachable(err)) return UNREACHABLE_TEXT;
  const detail = String(err?.message || err || '').trim() || 'The server gave no reason.';
  return `${what} could not be loaded: ${detail}`;
}

/**
 * auth-js gives up a token refresh it may retry (no answer, a gateway 5xx) as
 * AuthRetryableFetchError and keeps the stored session.
 */
export function isRetryableAuthFailure(err) {
  return !!err && (err.name === 'AuthRetryableFetchError' || isServerUnreachable(err));
}

/**
 * App.jsx: instead of the routes, which screen says why the app cannot go on?
 *
 *   { kind: 'unreachable' }  the server did not answer ("Couldn't reach the server")
 *   { kind: 'unchecked' }    the server answered with a refusal (401, 403,
 *                            42501, ...): the sign-in or the shop could not be
 *                            checked. Not "couldn't reach", not "not set up".
 *   null                     nothing failed, or a saved shop is showing
 *
 * `part` says what failed: 'session' (the stored sign-in could not be
 * confirmed while the server stalled), 'profile' (the users row) or 'tenant'.
 * Platform admins have no shop of their own, so a shop read never stops them.
 */
export function accessFailure({ session, sessionStalled, currentUser, profileReadFailure, tenantReadFailure, currentTenant }) {
  const kindOf = (err) => (isServerUnreachable(err) ? 'unreachable' : 'unchecked');
  if (!currentUser) {
    if (sessionStalled) return { kind: 'unreachable', part: 'session', error: sessionStalled };
    if (session && profileReadFailure) return { kind: kindOf(profileReadFailure), part: 'profile', error: profileReadFailure };
    return null;
  }
  if (currentUser.roles?.includes?.('GLOBAL_ADMIN')) return null;
  if (tenantReadFailure && !currentTenant) return { kind: kindOf(tenantReadFailure), part: 'tenant', error: tenantReadFailure };
  return null;
}

// ── Writes ──────────────────────────────────────────────────────────────────
//
// lib/writeOutcome's classifyWriteFailure reads a bare gateway answer (504
// "upstream request timeout", 502, 503) as the server refusing: "Not saved".
// The write may have committed behind the gateway (a pay run did, on a stall
// day). It is not changed (it also steers the frozen offline sale queue);
// screens outside that queue use classifyWrite below instead.

// The server answered "I never ran it" (PostgREST docs, Errors; source
// src/library/PostgREST/Error.hs at d8bc4465c204):
//   PGRST000  ConnectionUsageError: could not connect to the database (503)
//   PGRST002  no schema cache: the database was not reachable (503)
//   PGRST003  AcquisitionTimeoutUsageError: no pool connection in time (504)
//   57014     statement cancelled by its time limit: the transaction rolled back (500)
//   429       too many requests
// Nothing was saved. PGRST001 is NOT one of them: it is SQL.ClientError raised
// inside a QueryError/PipelineError ("Database client error. Retrying the
// connection."), i.e. the connection broke while the statement was running,
// after it was sent, so it may have committed.
const NOT_RUN_CODES = new Set(['PGRST000', 'PGRST002', 'PGRST003', '57014']);
// The connection to the database broke during the statement.
const BROKE_DURING = (code) => code === 'PGRST001' || /^08/.test(code);

/** An error's own words, never "[object Object]". '' when it has none. */
export function messageOf(err) {
  if (err == null) return '';
  if (typeof err === 'string') return err.trim();
  const m = err.message;
  return typeof m === 'string' ? m.trim() : '';
}

/**
 * Might a write that failed with this error have committed? True for no
 * answer at all (lib/writeOutcome isTransportFailure); for any 5xx or 408
 * with no PostgREST/SQLSTATE code (a gateway in front of the server: 502,
 * 503, 504, Cloudflare 520/524, an empty-body 408, or a bare gateway body);
 * and for a connection that broke during the statement (PGRST001, 08xxx).
 * False for anything the server itself answered, including "too busy, not
 * run" (PGRST000/002/003, 57014, 429), which provably saved nothing.
 */
export function mayHaveCommitted(err) {
  if (!err) return false;
  const code = String((typeof err === 'object' && err.code) || '').toUpperCase();
  if (code === 'PAYMENT_NOT_SENT') return false;   // held on this device before it was sent (lib/paymentOnTheWay)
  const status = Number(typeof err === 'object' ? err.status : NaN);
  if (NOT_RUN_CODES.has(code) || status === 429) return false;
  if (BROKE_DURING(code)) return true;
  if (isTransportFailure(err)) return true;
  if (!code && (status >= 500 || status === 408)) return true;
  if (!code && fromGateway(messageOf(err))) return true;
  return false;
}

/**
 * supabase-js (postgrest-js 2.99) puts the HTTP status on the call's result,
 * not on its error: a gateway's empty or HTML body arrives as
 * { message: body } with no status and no code. Wrap the awaited result at
 * the call site so the error carries the status too:
 *   const { error } = withStatus(await supabase.from('x').insert(row));
 * The result is returned as it was (same object); only a status the error
 * lacks is added. The shared client (lib/supabase) is not touched.
 */
export function withStatus(res) {
  const e = res?.error;
  const status = Number(res?.status);
  if (e && typeof e === 'object' && e.status == null && status > 0) {
    try { e.status = status; } catch { /* a frozen error keeps its shape */ }
  }
  return res;
}

/** Said when the server was too busy to run the write: it saved nothing. */
export const NOT_RUN_TEXT = 'The server was too busy to save it. Nothing was changed. Try again.';

/**
 * classifyWriteFailure with the gateway taken into account. Same shape:
 * { kind, title, detail, maySaved }. A write that may have committed is
 * UNCONFIRMED (never "Not saved"; keep what was typed, offer a re-read); one
 * the server did not run says so; anything else is the server's refusal in
 * its own words.
 */
export function classifyWrite(error, { noun = 'change' } = {}) {
  const detail = messageOf(error);
  // Held before it was sent (lib/paymentOnTheWay notSent): certain, also with no connection.
  if (error?.code === 'PAYMENT_NOT_SENT') return { kind: 'REJECTED', maySaved: false, title: 'Not saved', detail };
  if (mayHaveCommitted(error)) {
    return {
      kind: 'UNCONFIRMED', maySaved: true, title: `Couldn't confirm this ${noun}`,
      detail: detail || 'The server did not answer.',
    };
  }
  const code = String(error?.code || '').toUpperCase();
  if (NOT_RUN_CODES.has(code) || Number(error?.status) === 429) {
    return { kind: 'REJECTED', maySaved: false, title: 'Not saved', detail: NOT_RUN_TEXT };
  }
  // A refusal with no words (an empty body): the plain sentence, never
  // "[object Object]" (writeOutcome would stringify the object).
  if (!detail) {
    return { kind: 'REJECTED', maySaved: false, title: 'Not saved', detail: 'The server refused it and gave no reason.' };
  }
  return classifyWriteFailure(error, { noun });
}
