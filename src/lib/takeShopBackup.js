import { buildBackup, backupFileName, CHUNK_SIZE } from './backupFile';
import { withStatus } from './serverReach';

/**
 * Take the shop's backup and hand the file to the browser. Moved here
 * unchanged from the Backup page so the Dashboard notice's "Download backup"
 * makes exactly the same file through exactly the same calls:
 * shop_backup_manifest, then export_shop_table page by page.
 *
 * onProgress(label, fraction) is called before each table.
 * Returns { payload, rows, tableCount }. Throws on any failed call.
 */
export async function downloadShopBackup({ supabase, tenantId, tenantName, onProgress = () => {} }) {
  const { data: manifest, error: mErr } = withStatus(await supabase.rpc('shop_backup_manifest', { p_tenant_id: tenantId }));
  if (mErr) throw mErr;

  const tables = {};
  let done = 0;
  for (const m of manifest) {
    done += 1;
    onProgress(`Saving ${m.table}, ${done} of ${manifest.length} tables`, (done - 1) / manifest.length);
    const rows = [];
    // Paged by the server in primary-key order, so pages neither overlap
    // nor skip, and no single call approaches the time limit.
    for (let offset = 0; ; offset += CHUNK_SIZE) {
      const { data, error } = withStatus(await supabase.rpc('export_shop_table', {
        p_tenant_id: tenantId, p_table: m.table, p_offset: offset, p_limit: CHUNK_SIZE,
      }));
      if (error) throw error;
      rows.push(...(data || []));
      if (!data || data.length < CHUNK_SIZE) break;
    }
    tables[m.table] = rows;
  }

  const payload = buildBackup({
    tenantId,
    tenantName: tenantName || 'shop',
    tables,
    manifest,
    appVersion: import.meta?.env?.VITE_APP_VERSION || '',
  });

  const blob = new Blob([JSON.stringify(payload)], { type: 'application/json' });
  const url = URL.createObjectURL(blob);
  const a = document.createElement('a');
  a.href = url;
  a.download = backupFileName(tenantName, new Date());
  a.click();
  URL.revokeObjectURL(url);

  const rows = Object.values(payload.counts).reduce((x, y) => x + y, 0);
  return { payload, rows, tableCount: manifest.length };
}
