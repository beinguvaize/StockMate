import { describe, it, expect, vi } from 'vitest';
import { readFileSync } from 'fs';
import { join, dirname } from 'path';
import { fileURLToPath } from 'url';
import {
  needsSeatCheck, profileErrorKind, afterProfileError,
} from '../../supabase/functions/_shared/loginCreate.ts';

const here = dirname(fileURLToPath(import.meta.url));

describe('dynamic-service: seat pre-check', () => {
  it('a platform admin making a GLOBAL_ADMIN login is not asked (it takes no seat)', () => {
    expect(needsSeatCheck(true, ['GLOBAL_ADMIN'])).toBe(false);
    expect(needsSeatCheck(true, [' global_admin '])).toBe(false);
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
