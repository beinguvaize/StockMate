import { describe, it, expect, vi } from 'vitest';
import { readFileSync } from 'fs';
import { join, dirname } from 'path';
import { fileURLToPath } from 'url';
import {
  needsSeatCheck, profileErrorKind, afterProfileError,
  finishUnfinishedLogin, isAlreadyRegistered,
} from '../../supabase/functions/_shared/loginCreate.ts';

const here = dirname(fileURLToPath(import.meta.url));

describe('dynamic-service: seat pre-check', () => {
  it('a platform admin making a GLOBAL_ADMIN login is not asked (it takes no seat)', () => {
    expect(needsSeatCheck(true, ['GLOBAL_ADMIN'])).toBe(false);
    expect(needsSeatCheck(true, ['STAFF', 'GLOBAL_ADMIN'])).toBe(false);
  });
  it('another spelling of GLOBAL_ADMIN is not a platform admin: checked', () => {
    expect(needsSeatCheck(true, [' global_admin '])).toBe(true);
    expect(needsSeatCheck(true, ['global_admin'])).toBe(true);
    expect(needsSeatCheck(true, [' GLOBAL_ADMIN'])).toBe(true);
  });
  it('every other login is checked', () => {
    expect(needsSeatCheck(true, ['STAFF'])).toBe(true);
    expect(needsSeatCheck(false, ['GLOBAL_ADMIN'])).toBe(true); // refused earlier anyway
    expect(needsSeatCheck(false, undefined)).toBe(true);
  });
});

describe('dynamic-service: after the profile write failed', () => {
  it('a database answer is a proven refusal', () => {
    expect(profileErrorKind({ code: '23514', message: 'PLAN_USER_LIMIT: ...' })).toBe('REFUSED');
    expect(profileErrorKind({ code: 'PGRST204' })).toBe('REFUSED');
  });
  it('no code, a gateway status or a broken DB connection is unknown', () => {
    expect(profileErrorKind({ message: 'TypeError: fetch failed', code: '' })).toBe('UNKNOWN');
    expect(profileErrorKind({ code: '504' })).toBe('UNKNOWN');
    expect(profileErrorKind({ code: '08006' })).toBe('UNKNOWN');
    expect(profileErrorKind(null)).toBe('UNKNOWN');
  });

  it('refused: delete the auth user without a re-read', async () => {
    const reread = vi.fn();
    expect(await afterProfileError({ code: '23514' }, reread)).toBe('delete_auth');
    expect(reread).not.toHaveBeenCalled();
  });
  it('unknown and the row is there: the login was created', async () => {
    expect(await afterProfileError({ code: '' }, async () => ({ found: true }))).toBe('success');
  });
  it('unknown and the row is proven absent: delete', async () => {
    expect(await afterProfileError({ code: '' }, async () => ({ found: false }))).toBe('delete_auth');
  });
  it('unknown and the re-read fails: keep the auth user', async () => {
    expect(await afterProfileError({ code: '' }, async () => ({ found: false, error: { message: 'x' } }))).toBe('keep');
    expect(await afterProfileError({ code: '' }, async () => { throw new Error('down'); })).toBe('keep');
  });

  it('index.ts never calls deleteUser outside the delete_auth branch', () => {
    const src = readFileSync(join(here, '../../supabase/functions/dynamic-service/index.ts'), 'utf8');
    const calls = src.split('auth.admin.deleteUser').length - 1;
    expect(calls).toBe(1);
    const before = src.slice(0, src.indexOf('auth.admin.deleteUser'));
    expect(before.slice(before.lastIndexOf('if ('))).toMatch(/next === "delete_auth"/);
  });
});

describe('dynamic-service: retry after a login left unfinished', () => {
  const T = 'tenant-a';
  it('knows the auth API "already registered" answers', () => {
    expect(isAlreadyRegistered('A user with this email address has already been registered')).toBe(true);
    expect(isAlreadyRegistered('User already registered')).toBe(true);
    expect(isAlreadyRegistered('Password should be at least 6 characters')).toBe(false);
    expect(isAlreadyRegistered(undefined)).toBe(false);
  });
  it('finishes only an auth user with no profile, made for the same shop', () => {
    expect(finishUnfinishedLogin({ id: 'u1', tenant_id: T }, false, T)).toBe('finish');
  });
  it('refuses when a profile exists (a real login: email taken)', () => {
    expect(finishUnfinishedLogin({ id: 'u1', tenant_id: T }, true, T)).toBe('refuse');
  });
  it('refuses when the auth user belongs to another shop, or names none', () => {
    expect(finishUnfinishedLogin({ id: 'u1', tenant_id: 'tenant-b' }, false, T)).toBe('refuse');
    expect(finishUnfinishedLogin({ id: 'u1', tenant_id: null }, false, T)).toBe('refuse');
    expect(finishUnfinishedLogin({ id: 'u1', tenant_id: T }, false, null)).toBe('refuse');
  });
  it('refuses when no auth user was found', () => {
    expect(finishUnfinishedLogin(null, false, T)).toBe('refuse');
    expect(finishUnfinishedLogin({ id: null, tenant_id: T }, false, T)).toBe('refuse');
  });
  it('the function wires it: lookup, profile re-read, then the same profile write', () => {
    const src = readFileSync(join(here, '../../supabase/functions/dynamic-service/index.ts'), 'utf8');
    const i = src.indexOf('isAlreadyRegistered(authError.message)');
    expect(i).toBeGreaterThan(0);
    const branch = src.slice(i, src.indexOf('userId = authData.user.id'));
    expect(branch).toContain('auth_login_by_email');
    expect(branch).toContain('finishUnfinishedLogin(found, profileExists, targetTenantId)');
    expect(branch).toContain('updateUserById(found.id');
    // read failures are said, not swallowed
    expect(branch).toContain('could not check');
  });
});
