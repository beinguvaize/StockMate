import { describe, it, expect, vi } from 'vitest';
import { readFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import {
  isMissingRpc, fetchBackupStatus, recordDownload, snoozeKey, isSnoozed, snooze, showFreshNotice,
  driveFileMark, driveLastMark, fmtBackupWhen, nextDriveRun,
} from './backupStatus';

const memory = () => {
  const m = new Map();
  return { getItem: (k) => (m.has(k) ? m.get(k) : null), setItem: (k, v) => m.set(k, String(v)) };
};

describe('feature detection', () => {
  it('knows a missing function from a real failure', () => {
    expect(isMissingRpc({ code: 'PGRST202', message: 'Could not find the function public.backup_status' })).toBe(true);
    expect(isMissingRpc({ code: '42883', message: 'function public.backup_status(uuid) does not exist' })).toBe(true);
    expect(isMissingRpc({ code: '42501', message: 'RESTORE_FORBIDDEN: only the owner' })).toBe(false);
    expect(isMissingRpc(null)).toBe(false);
  });

  it('returns null, and shows nothing, on a server without backup_status', async () => {
    const supabase = { rpc: vi.fn(async () => ({ data: null, error: { code: 'PGRST202', message: 'Could not find the function' } })) };
    const s = await fetchBackupStatus(supabase, 't1');
    expect(s).toBeNull();
    expect(showFreshNotice(s)).toBe(false);
  });

  it('passes a chosen file to the same call', async () => {
    const supabase = { rpc: vi.fn(async () => ({ data: { needs_fresh_backup: false }, error: null })) };
    await fetchBackupStatus(supabase, 't1', { tables: ['a', 'b'], format: 2 });
    expect(supabase.rpc).toHaveBeenCalledWith('backup_status', { p_tenant_id: 't1', p_tables: ['a', 'b'], p_format: 2 });
  });

  it('shows the notice only when the server says a fresh backup is needed', () => {
    expect(showFreshNotice({ needs_fresh_backup: true })).toBe(true);
    expect(showFreshNotice({ needs_fresh_backup: false })).toBe(false);
    expect(showFreshNotice(null)).toBe(false);
  });
});

describe('recording a download', () => {
  it("sends the file's own format and table names", async () => {
    const supabase = { rpc: vi.fn(async () => ({ data: 'id', error: null })) };
    const r = await recordDownload(supabase, 't1', { format: 2, tables: { sales: [], products: [] } });
    expect(r.ok).toBe(true);
    expect(supabase.rpc).toHaveBeenCalledWith('record_shop_backup', {
      p_tenant_id: 't1', p_kind: 'download', p_format: 2, p_tables: ['sales', 'products'],
    });
  });

  it('hands back a real failure instead of hiding it', async () => {
    const err = { code: '500', message: 'boom' };
    const supabase = { rpc: vi.fn(async () => ({ data: null, error: err })) };
    const spy = vi.spyOn(console, 'error').mockImplementation(() => {});
    const r = await recordDownload(supabase, 't1', { format: 2, tables: { a: [] } });
    expect(r).toEqual({ ok: false, error: err });
    expect(spy).toHaveBeenCalled();
    spy.mockRestore();
  });
});

describe('Remind me tomorrow', () => {
  it('hides for the rest of the day, per login and shop, and is back the next day', () => {
    const st = memory();
    snooze('u1', 't1', '2026-11-28', st);
    expect(isSnoozed('u1', 't1', '2026-11-28', st)).toBe(true);
    expect(isSnoozed('u1', 't1', '2026-11-29', st)).toBe(false);
    expect(isSnoozed('u2', 't1', '2026-11-28', st)).toBe(false);
    expect(isSnoozed('u1', 't2', '2026-11-28', st)).toBe(false);
    expect(snoozeKey('u1', 't1')).toContain('u1');
  });

  it('survives storage that throws', () => {
    const bad = { getItem() { throw new Error('blocked'); }, setItem() { throw new Error('blocked'); } };
    expect(isSnoozed('u1', 't1', '2026-11-28', bad)).toBe(false);
    expect(() => snooze('u1', 't1', '2026-11-28', bad)).not.toThrow();
  });
});

describe('marks on Drive files', () => {
  const status = {
    needs_fresh_backup: false,
    last_drive_at: '2026-11-29T21:00:05Z',
    last_drive_restorable: true,
    backups: [
      { kind: 'drive', ref: 'new', taken_at: '2026-11-29T21:00:05Z', restorable: true },
      { kind: 'download', ref: null, taken_at: '2026-11-28T10:42:00Z', restorable: true },
      { kind: 'drive', ref: 'rec-old', taken_at: '2026-11-27T21:00:00Z', restorable: false },
    ],
  };

  it("uses the server's verdict for a recorded file", () => {
    expect(driveFileMark({ id: 'new', createdTime: '2026-11-29T21:00:04Z' }, status)).toBe('fresh');
    expect(driveFileMark({ id: 'rec-old', createdTime: '2026-11-27T21:00:00Z' }, status)).toBe('old');
  });

  it('calls an unrecorded file old only when it predates every restorable backup', () => {
    expect(driveFileMark({ id: 'x', createdTime: '2026-11-26T21:00:00Z' }, status)).toBe('old');
    expect(driveFileMark({ id: 'y', createdTime: '2026-11-29T22:00:00Z' }, status)).toBeNull();
    expect(driveFileMark({ id: 'z', createdTime: '2026-11-26T21:00:00Z' }, { backups: [] })).toBe('old');
  });

  it('marks nothing without the server', () => {
    expect(driveFileMark({ id: 'x', createdTime: '2026-11-26T21:00:00Z' }, null)).toBeNull();
    expect(driveLastMark({ last_backup_at: '2026-11-26T21:00:00Z' }, null)).toBeNull();
  });

  it("reads Drive's last backup from the matching record", () => {
    expect(driveLastMark({ last_backup_at: '2026-11-29T21:00:09Z' }, status)).toBe('fresh');
    expect(driveLastMark({ last_backup_at: '2026-11-29T21:00:09Z' }, { ...status, last_drive_restorable: false })).toBe('old');
    expect(driveLastMark({ last_backup_at: '2026-11-26T21:00:00Z' }, { ...status, last_drive_at: null })).toBe('old');
  });
});

describe('words', () => {
  it('says today for today and the date otherwise', () => {
    const now = new Date('2026-11-28T10:42:00Z'); // 4:12 pm IST
    expect(fmtBackupWhen('2026-11-28T10:42:00Z', now)).toBe('today, 4:12 pm');
    expect(fmtBackupWhen('2026-11-26T16:10:00Z', now)).toBe('26 Nov 2026, 9:40 pm');
    expect(fmtBackupWhen('', now)).toBe('');
  });

  it('names the next nightly run (21:00 UTC)', () => {
    expect(nextDriveRun(new Date('2026-11-28T10:42:00Z'))).toBe('Tonight, 2:30 am');
  });
});

describe('the pages keep every existing call', () => {
  const here = dirname(fileURLToPath(import.meta.url));
  const PAGE = readFileSync(join(here, '..', 'pages', 'BackupRestore.jsx'), 'utf8');
  const EDGE = readFileSync(join(here, '..', '..', 'supabase', 'functions', 'drive-backup', 'index.ts'), 'utf8');

  it('still calls restore_begin, restore_stage, restore_apply, restore_undo, restore_last', () => {
    for (const fn of ['restore_begin', 'restore_stage', 'restore_apply', 'restore_undo', 'restore_last', 'drive_backup_status']) {
      expect(PAGE).toContain(`rpc('${fn}'`);
    }
  });

  it('records a Drive backup only after the upload, and never fails the backup for it', () => {
    const up = EDGE.indexOf('await upload(token');
    const rec = EDGE.indexOf('rpc("record_shop_backup"');
    expect(up).toBeGreaterThan(0);
    expect(rec).toBeGreaterThan(up);
    expect(EDGE).toMatch(/p_kind: "drive"/);
    expect(EDGE).toMatch(/if \(recErr\) \{[\s\S]{0,200}console\.error/);
  });
});
