import { describe, it, expect } from 'vitest';
import { isServerUnreachable, readFailureText, accessFailure, isRetryableAuthFailure, mayHaveCommitted, UNREACHABLE_TEXT } from './serverReach';
import { storedSignInUserId } from './storedSignIn';

describe('the server did not answer, or said no', () => {
  it('reads a bare gateway reply as unreachable (supabase-js turns a 504 body into { message })', () => {
    expect(isServerUnreachable({ message: 'upstream request timeout' })).toBe(true);
    expect(isServerUnreachable({ message: '', status: 504 })).toBe(true);
    expect(isServerUnreachable({ message: 'x', status: 502 })).toBe(true);
    expect(isServerUnreachable({ code: 'PGRST003', message: 'Timed out acquiring connection from connection pool.' })).toBe(true);
    expect(isServerUnreachable({ code: '57014', message: 'canceling statement due to statement timeout' })).toBe(true);
    expect(isServerUnreachable(new TypeError('Failed to fetch'))).toBe(true);
    expect(isServerUnreachable(Object.assign(new Error('Timed out: profile load'), {}))).toBe(true);
    expect(isServerUnreachable({ kind: 'connection', message: 'x' })).toBe(true);
    expect(isServerUnreachable({ reason: 'read_failed', message: 'x' })).toBe(true);
  });

  it.each([
    '<!DOCTYPE html>\n<html><head><title>app | Something else</title></head></html>',
    '  <html><body><h1>Down</h1></body></html>',
    '521: Web server is down', '520: Web server is returning an unknown error',
    '503 Service Temporarily Unavailable', '500 Internal Server Error', 'error code: 521',
  ])('reads a gateway page or line as unreachable: %s', (message) => {
    expect(isServerUnreachable({ message })).toBe(true);
    expect(mayHaveCommitted({ message })).toBe(true);
  });

  it.each([
    { message: '<b>5 kg</b> is not a quantity', code: 'P0001' },
    { message: '521: Web server is down', code: 'P0001' },
    { message: '500 rows at most in one file' }, { message: 'Invoice 520: not found' },
  ])('not one: %o', (err) => {
    expect(isServerUnreachable(err)).toBe(false);
    expect(mayHaveCommitted(err)).toBe(false);
  });

  it('keeps the database\'s own refusals as refusals', () => {
    expect(isServerUnreachable({ code: '42501', message: 'permission denied for table payroll' })).toBe(false);
    expect(isServerUnreachable({ code: 'P0001', message: 'A pay run timeout rule' })).toBe(false);
    expect(isServerUnreachable({ code: '23505', message: 'duplicate key value' })).toBe(false);
    expect(isServerUnreachable(null)).toBe(false);
  });

  it('says the plain sentence for a stall and the server\'s words otherwise', () => {
    expect(readFailureText({ message: 'upstream request timeout' }, { what: 'The staff list' })).toBe(UNREACHABLE_TEXT);
    expect(UNREACHABLE_TEXT).toBe("Couldn't reach the server. Nothing was changed. Try again.");
    expect(readFailureText({ code: '42P01', message: 'relation does not exist' }, { what: 'The staff list' }))
      .toBe('The staff list could not be loaded: relation does not exist');
  });
});

describe('the whole-app "could not reach / could not check" screen', () => {
  const owner = { id: 'u', roles: ['OWNER'] };
  const kindOf = (args) => { const f = accessFailure(args); return f && `${f.kind}/${f.part}`; };

  it('a stall on the profile or the shop says the server did not answer', () => {
    expect(kindOf({ session: {}, currentUser: null, profileReadFailure: { status: 504 } })).toBe('unreachable/profile');
    expect(kindOf({ session: {}, currentUser: null, profileReadFailure: { message: 'upstream request timeout' } })).toBe('unreachable/profile');
    expect(kindOf({ session: {}, currentUser: owner, tenantReadFailure: { status: 504 }, currentTenant: null })).toBe('unreachable/tenant');
  });

  it('a real refusal keeps its own words: the sign-in could not be checked', () => {
    expect(kindOf({ session: {}, currentUser: null, profileReadFailure: { status: 401, message: 'JWT expired', code: 'PGRST301' } })).toBe('unchecked/profile');
    expect(kindOf({ session: {}, currentUser: null, profileReadFailure: { status: 403, code: '42501', message: 'permission denied for table users' } })).toBe('unchecked/profile');
    expect(kindOf({ session: {}, currentUser: owner, tenantReadFailure: { code: '42501', message: 'permission denied' }, currentTenant: null })).toBe('unchecked/tenant');
  });

  it('a stored sign-in auth could not confirm during a stall is "unreachable", not Login', () => {
    expect(kindOf({ session: null, sessionStalled: new Error('getSession timed out'), currentUser: null })).toBe('unreachable/session');
  });

  it('nothing when a saved shop is showing, for an admin, or when nothing failed', () => {
    expect(accessFailure({ session: {}, currentUser: owner, tenantReadFailure: { status: 504 }, currentTenant: { id: 't' } })).toBe(null);
    expect(accessFailure({ session: {}, currentUser: { roles: ['GLOBAL_ADMIN'] }, tenantReadFailure: {}, currentTenant: null })).toBe(null);
    expect(accessFailure({ session: {}, currentUser: null, profileReadFailure: null })).toBe(null);
    expect(accessFailure({ session: null, currentUser: null, profileReadFailure: { status: 504 } })).toBe(null);
    expect(accessFailure({ session: {}, currentUser: owner, sessionStalled: new Error('x'), currentTenant: { id: 't' } })).toBe(null);
  });
});

describe('a stored sign-in the server could not confirm', () => {
  const store = (v) => ({ getItem: (k) => (k === 'sm-auth-token' ? v : null) });
  it('reads the stored user without touching auth', () => {
    expect(storedSignInUserId(store(JSON.stringify({ access_token: 'a', refresh_token: 'r', user: { id: 'u1' } })))).toBe('u1');
    expect(storedSignInUserId(store(JSON.stringify({ currentSession: { refresh_token: 'r', user: { id: 'u2' } } })))).toBe('u2');
    expect(storedSignInUserId(store(null))).toBe(null);
    expect(storedSignInUserId(store('not json'))).toBe(null);
    expect(storedSignInUserId(store(JSON.stringify({ access_token: 'a', user: { id: 'u' } })))).toBe(null);
  });
  it('only a retryable auth failure counts; a refused refresh leads to Login', () => {
    expect(isRetryableAuthFailure(Object.assign(new Error('x'), { name: 'AuthRetryableFetchError', status: 504 }))).toBe(true);
    expect(isRetryableAuthFailure(new Error('getSession timed out'))).toBe(true);
    expect(isRetryableAuthFailure(Object.assign(new Error('Invalid Refresh Token: Refresh Token Not Found'), { name: 'AuthApiError', status: 400, code: 'refresh_token_not_found' }))).toBe(false);
    expect(isRetryableAuthFailure(null)).toBe(false);
  });
});
