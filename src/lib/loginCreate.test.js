import { describe, it, expect, vi } from 'vitest';
import { readFileSync } from 'fs';
import { join, dirname } from 'path';
import { fileURLToPath } from 'url';
import {
  needsSeatCheck, profileErrorKind, afterProfileError,
  unfinishedLoginAction, isAlreadyRegistered, ALREADY_REGISTERED_TEXT, LOGIN_IN_PROGRESS_TEXT, UNFINISHED_MIN_AGE_SECONDS,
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

  it('index.ts deletes an auth user only in the delete_auth branch or the proven-unfinished recovery', () => {
    const src = readFileSync(join(here, '../../supabase/functions/dynamic-service/index.ts'), 'utf8');
    const parts = src.split('auth.admin.deleteUser');
    expect(parts.length - 1).toBe(2);
    // 1st: the recovery, after unfinishedLoginAction said "recreate"
    const rec = parts[0].slice(parts[0].lastIndexOf('unfinishedLoginAction('));
    expect(rec).toMatch(/action === "wait"/);
    expect(rec).toMatch(/action !== "recreate"/);
    // 2nd: after a proven profile refusal
    const before = parts.slice(0, 2).join('auth.admin.deleteUser');
    expect(before.slice(before.lastIndexOf('if ('))).toMatch(/next === "delete_auth"/);
  });
});

describe('dynamic-service: retry after a login left unfinished', () => {
  const T = 'tenant-a';
  const ours = { id: 'u1', pending_login_tenant: T, last_sign_in_at: null, has_profile: false, age_seconds: 600 };
  it('knows the auth API "already registered" answers', () => {
    expect(isAlreadyRegistered('A user with this email address has already been registered')).toBe(true);
    expect(isAlreadyRegistered('User already registered')).toBe(true);
    expect(isAlreadyRegistered('Password should be at least 6 characters')).toBe(false);
    expect(isAlreadyRegistered(undefined)).toBe(false);
  });
  it('genuine unfinished login (our APP marker, no profile, never signed in): made again', () => {
    expect(unfinishedLoginAction(ours, T)).toBe('recreate');
  });
  it('ATTACK: a self-signed-up account that put the shop id in its own user metadata is refused', () => {
    // auth_login_by_email never returns user metadata; the stranger has no APP marker.
    expect(unfinishedLoginAction({ id: 'evil', pending_login_tenant: null, last_sign_in_at: null, has_profile: false }, T)).toBe('refuse');
    // even if user metadata were passed along, it is not looked at
    expect(unfinishedLoginAction({ id: 'evil', tenant_id: T, user_metadata: { tenant_id: T }, has_profile: false }, T)).toBe('refuse');
  });
  it('an account that has signed in once is refused (a live session may exist)', () => {
    expect(unfinishedLoginAction({ ...ours, last_sign_in_at: '2026-12-17T03:00:00Z' }, T)).toBe('refuse');
  });
  it('refused when a profile exists (any shop), the marker names another shop, or the answer is unsure', () => {
    expect(unfinishedLoginAction({ ...ours, has_profile: true }, T)).toBe('refuse');
    expect(unfinishedLoginAction({ ...ours, has_profile: undefined }, T)).toBe('refuse');
    expect(unfinishedLoginAction({ ...ours, pending_login_tenant: 'tenant-b' }, T)).toBe('refuse');
    expect(unfinishedLoginAction(ours, null)).toBe('refuse');
    expect(unfinishedLoginAction(null, T)).toBe('refuse');
    expect(unfinishedLoginAction({ ...ours, id: null }, T)).toBe('refuse');
  });
  it('N1: a login younger than 2 minutes may be another call in flight: wait, never delete', () => {
    expect(UNFINISHED_MIN_AGE_SECONDS).toBe(120);
    expect(unfinishedLoginAction({ ...ours, age_seconds: 0 }, T)).toBe('wait');
    expect(unfinishedLoginAction({ ...ours, age_seconds: 119 }, T)).toBe('wait');
    expect(unfinishedLoginAction({ ...ours, age_seconds: 120 }, T)).toBe('recreate');
    // Unknown age (older server function, bad value) is never a reason to delete.
    expect(unfinishedLoginAction({ ...ours, age_seconds: undefined }, T)).toBe('wait');
    expect(unfinishedLoginAction({ ...ours, age_seconds: 'x' }, T)).toBe('wait');
    // A stranger's young account is still refused outright (not "wait").
    expect(unfinishedLoginAction({ ...ours, pending_login_tenant: null, age_seconds: 1 }, T)).toBe('refuse');
    expect(LOGIN_IN_PROGRESS_TEXT).toMatch(/try again in a moment/);
  });
  it('N1: the function answers 409 with the try-again sentence on "wait", before any delete', () => {
    const src = readFileSync(join(here, '../../supabase/functions/dynamic-service/index.ts'), 'utf8');
    const i = src.indexOf('action === "wait"');
    expect(i).toBeGreaterThan(0);
    expect(i).toBeLessThan(src.indexOf('deleteUser(found.id)'));
    expect(src.slice(i, i + 250)).toMatch(/LOGIN_IN_PROGRESS_TEXT[\s\S]*status: 409/);
  });
  it('the function: APP marker on create, delete-and-make-again (no password update), clear sentence otherwise, marker cleared', () => {
    const src = readFileSync(join(here, '../../supabase/functions/dynamic-service/index.ts'), 'utf8');
    expect(src).toMatch(/app_metadata: \{ pending_login_tenant: targetTenantId \}/);
    const i = src.indexOf('isAlreadyRegistered(authError.message)');
    expect(i).toBeGreaterThan(0);
    const branch = src.slice(i, src.indexOf('const userId: string = authData.user!.id'));
    expect(branch).toContain('auth_login_by_email');
    expect(branch).toContain('unfinishedLoginAction(found, targetTenantId)');
    expect(branch).toContain('deleteUser(found.id)');
    expect(branch).toContain('createLogin()');
    expect(branch).not.toContain('updateUserById');
    expect(branch).not.toMatch(/user_metadata|raw_user_meta_data/);
    expect(branch).toContain('ALREADY_REGISTERED_TEXT');
    expect(src).toMatch(/app_metadata: \{ pending_login_tenant: null \}/);
    expect(ALREADY_REGISTERED_TEXT).toMatch(/already exists/);
  });
});
