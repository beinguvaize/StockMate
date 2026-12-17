import { describe, it, expect } from 'vitest';
import { isServerUnreachable, readFailureText, showServerUnreachable, UNREACHABLE_TEXT } from './serverReach';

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

describe('the whole-app "could not reach the server" screen', () => {
  const owner = { id: 'u', roles: ['OWNER'] };
  it('shows when the profile or the shop could not be read', () => {
    expect(showServerUnreachable({ session: {}, currentUser: null, profileUnreachable: { status: 504 } })).toBe(true);
    expect(showServerUnreachable({ session: {}, currentUser: owner, tenantUnreachable: { status: 504 }, currentTenant: null })).toBe(true);
  });
  it('not when a saved shop is showing, for an admin, or when nothing failed', () => {
    expect(showServerUnreachable({ session: {}, currentUser: owner, tenantUnreachable: { status: 504 }, currentTenant: { id: 't' } })).toBe(false);
    expect(showServerUnreachable({ session: {}, currentUser: { roles: ['GLOBAL_ADMIN'] }, tenantUnreachable: {}, currentTenant: null })).toBe(false);
    expect(showServerUnreachable({ session: {}, currentUser: null, profileUnreachable: null })).toBe(false);
    expect(showServerUnreachable({ session: null, currentUser: null, profileUnreachable: { status: 504 } })).toBe(false);
  });
});
