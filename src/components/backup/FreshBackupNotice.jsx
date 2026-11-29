import React, { useCallback, useEffect, useState } from 'react';
import { Download } from 'lucide-react';
import { supabase } from '../../lib/supabase';
import { useTenant } from '../../context/TenantContext';
import { useAuth } from '../../context/AuthContext';
import { useNotifications } from '../../context/NotificationContext';
import { Button } from '../ui/button';
import { todayISOInAppTZ } from '../../lib/utils';
import { downloadShopBackup } from '../../lib/takeShopBackup';
import {
  fetchBackupStatus, recordDownload, isSnoozed, snooze, showFreshNotice,
} from '../../lib/backupStatus';

/**
 * "Download a new backup" (approved backupnotice-01 / -02). In the page, never
 * over it: nothing is blocked. No close button; "Remind me tomorrow" hides it
 * for the rest of the day only.
 */
export function FreshBackupNote({ onDownload, busy = false, onSnooze, testId = 'fresh-backup-notice' }) {
  return (
    <div role="status" data-testid={testId}
      className="flex flex-wrap items-center gap-3.5 rounded-[14px] border border-[#F7D9AE] bg-amber-soft px-4 py-3.5">
      <span className="grid h-9 w-9 shrink-0 place-items-center rounded-[10px] bg-white text-amber-text">
        <Download size={18} aria-hidden="true" />
      </span>
      <div className="min-w-[200px] flex-1">
        <b className="block font-tight text-[15px] font-semibold text-ink">Download a new backup</b>
        <span className="mt-0.5 block text-[13px] text-[#7c3d06]">
          This update changed how backups are saved. Backups taken before this update cannot be restored.
        </span>
      </div>
      <div className="flex shrink-0 items-center gap-2">
        {onSnooze && (
          <Button variant="ghost" className="bg-transparent px-3 text-[#7c3d06] hover:bg-[#FBE3C2] hover:text-[#7c3d06]" onClick={onSnooze} data-testid="fresh-backup-snooze">
            Remind me tomorrow
          </Button>
        )}
        <Button onClick={onDownload} disabled={busy} data-testid="fresh-backup-download">
          {busy ? <>Saving…</> : <><Download /> Download backup</>}
        </Button>
      </div>
    </div>
  );
}

/** The Dashboard's copy: owners only, and only when the server says so. */
export default function DashboardBackupNotice() {
  const { currentTenantId, currentTenant } = useTenant();
  const { isOwner, currentUser } = useAuth();
  const { addNotification } = useNotifications();
  const [status, setStatus] = useState(null);
  const [busy, setBusy] = useState(false);
  const [snoozed, setSnoozed] = useState(false);
  const userId = currentUser?.id;

  const load = useCallback(async () => {
    if (!isOwner || !currentTenantId) { setStatus(null); return; }
    setStatus(await fetchBackupStatus(supabase, currentTenantId));
  }, [isOwner, currentTenantId]);

  useEffect(() => { load(); }, [load]);
  useEffect(() => {
    setSnoozed(isSnoozed(userId, currentTenantId, todayISOInAppTZ()));
  }, [userId, currentTenantId]);

  if (!isOwner || snoozed || !showFreshNotice(status)) return null;

  const download = async () => {
    if (busy) return;
    setBusy(true);
    try {
      const { payload, rows, tableCount } = await downloadShopBackup({
        supabase, tenantId: currentTenantId, tenantName: currentTenant?.name,
      });
      addNotification(`Backup saved: ${rows.toLocaleString('en-IN')} rows across ${tableCount} tables`, 'success');
      const rec = await recordDownload(supabase, currentTenantId, payload);
      if (rec.error) addNotification(`The backup was saved, but the app could not note it: ${rec.error.message || rec.error}`, 'error');
      await load();
    } catch (err) {
      console.error('[backup] failed:', err);
      addNotification(`Backup failed: ${err.message || err}`, 'error');
    } finally {
      setBusy(false);
    }
  };

  const later = () => {
    snooze(userId, currentTenantId, todayISOInAppTZ());
    setSnoozed(true);
  };

  return (
    <div className="m-rise mb-3">
      <FreshBackupNote onDownload={download} busy={busy} onSnooze={later} />
    </div>
  );
}
