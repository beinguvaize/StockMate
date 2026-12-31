import { withStatus } from './serverReach';
/**
 * The "take a fresh backup" notice: when the shop has no backup that the
 * current restore would accept.
 *
 * The verdict is the server's (backup_status, 20261203_shop_backup_records.sql),
 * which applies restore's own rule. Nothing here decides whether a file can be
 * restored; this file only reads the answer, records a download, and keeps the
 * per-login "Remind me tomorrow".
 *
 * Feature-detected: on a database without backup_status (production until the
 * migration lands) every call here returns null and nothing new is shown.
 */

/** PostgREST / Postgres "that function does not exist". */
export function isMissingRpc(error) {
  if (!error) return false;
  const code = String(error.code || '');
  if (code === 'PGRST202' || code === '42883') return true;
  return /could not find the function|function .* does not exist/i.test(String(error.message || ''));
}

/**
 * backup_status for a shop, or null when the server has no such function or
 * the call failed (logged). `file` = { tables, format } asks for the verdict
 * on a chosen file as well.
 */
export async function fetchBackupStatus(supabase, tenantId, file = null) {
  if (!tenantId) return null;
  const args = { p_tenant_id: tenantId };
  if (file) {
    args.p_tables = file.tables;
    args.p_format = file.format ?? null;
  }
  const { data, error } = withStatus(await supabase.rpc('backup_status', args));
  if (error) {
    if (!isMissingRpc(error)) console.error('[backup] status failed:', error);
    return null;
  }
  return data || null;
}

/**
 * Note a downloaded backup. Returns { ok, missing, error }. A failure is
 * logged and handed back so the page can say so: the file itself is already
 * saved, but the notice would keep asking for one.
 */
export async function recordDownload(supabase, tenantId, payload) {
  const { error } = withStatus(await supabase.rpc('record_shop_backup', {
    p_tenant_id: tenantId,
    p_kind: 'download',
    p_format: payload.format,
    p_tables: Object.keys(payload.tables || {}),
  }));
  if (!error) return { ok: true };
  if (isMissingRpc(error)) return { ok: false, missing: true };
  console.error('[backup] could not record the download:', error);
  return { ok: false, error };
}

// ── Remind me tomorrow ─────────────────────────────────────────────────────
// Per login and per shop, in this browser. It hides the notice for the rest of
// the day it was pressed (in the app's time zone); the next day it is back,
// until a backup restore would accept exists.

export const snoozeKey = (userId, tenantId) => `bl_backup_notice_snooze:${userId || 'anon'}:${tenantId || ''}`;

export function isSnoozed(userId, tenantId, today, storage = globalThis.localStorage) {
  try {
    return storage?.getItem(snoozeKey(userId, tenantId)) === today;
  } catch {
    return false;
  }
}

export function snooze(userId, tenantId, today, storage = globalThis.localStorage) {
  try {
    storage?.setItem(snoozeKey(userId, tenantId), today);
  } catch { /* storage blocked: the notice just stays */ }
}

/** Show the notice? Only with an answer from the server that says so. */
export const showFreshNotice = (status) => !!status && status.needs_fresh_backup === true;

// ── marks on the Backup page ───────────────────────────────────────────────

/**
 * A Drive file's mark: 'old' (cannot be restored), 'fresh', or null (unknown,
 * no mark). A file the server recorded gets the server's verdict. A file with
 * no record was made before recording began; it counts as old only when it is
 * older than every backup the restore accepts (or there is none), which is the
 * case for every file made before the update that changed the tables.
 */
export function driveFileMark(file, status) {
  if (!status || !file) return null;
  const rec = (status.backups || []).find((b) => b.kind === 'drive' && b.ref && b.ref === file.id);
  if (rec) return rec.restorable ? 'fresh' : 'old';
  const made = Date.parse(file.createdTime);
  if (Number.isNaN(made)) return null;
  const firstGood = (status.backups || [])
    .filter((b) => b.restorable)
    .map((b) => Date.parse(b.taken_at))
    .filter((t) => !Number.isNaN(t))
    .sort((a, b) => a - b)[0];
  if (firstGood == null || made < firstGood) return 'old';
  return null;
}

/** "today, 4:12 pm" / "26 Nov 2026, 9:40 pm". */
export function fmtBackupWhen(iso, now = new Date()) {
  if (!iso) return '';
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return '';
  const time = d.toLocaleTimeString('en-IN', { hour: 'numeric', minute: '2-digit', hour12: true }).toLowerCase();
  if (d.toDateString() === now.toDateString()) return `today, ${time}`;
  const day = d.toLocaleDateString('en-IN', { day: 'numeric', month: 'short', year: 'numeric' });
  return `${day}, ${time}`;
}

/**
 * The mark for Drive's "Last backup" line. drive_backup_status gives a time,
 * not a file id, so the newest Drive record stands for it when the two agree
 * (the record is written seconds before last_backup_at).
 */
export function driveLastMark(drive, status) {
  if (!status || !drive?.last_backup_at) return null;
  const at = Date.parse(drive.last_backup_at);
  const rec = Date.parse(status.last_drive_at || '');
  if (!Number.isNaN(rec) && !Number.isNaN(at) && Math.abs(at - rec) < 10 * 60 * 1000) {
    return status.last_drive_restorable ? 'fresh' : 'old';
  }
  return driveFileMark({ id: null, createdTime: drive.last_backup_at }, status);
}

/** When the nightly Drive job runs next (cron 21:00 UTC), as "Tonight, 2:30 am". */
export function nextDriveRun(now = new Date()) {
  const next = new Date(Date.UTC(now.getUTCFullYear(), now.getUTCMonth(), now.getUTCDate(), 21, 0, 0));
  if (next <= now) next.setUTCDate(next.getUTCDate() + 1);
  const time = next.toLocaleTimeString('en-IN', { hour: 'numeric', minute: '2-digit', hour12: true }).toLowerCase();
  const hours = (next - now) / 3600000;
  return `${hours <= 18 ? 'Tonight' : 'Tomorrow night'}, ${time}`;
}
