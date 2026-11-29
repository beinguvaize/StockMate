/**
 * The product update path (useInventory.updateProduct), as plain functions so
 * it can be tested without a browser. Behaviour is the hook's, unchanged:
 *
 *   desktop      queue + cache + optimistic state, no network, no re-read
 *   web, ok      PATCH, then re-read the inventory (fire and forget)
 *   web, offline queue + cache + optimistic state, { queued: true }
 *                if it can be queued; otherwise the transport error as is
 *   desktop, local write failed: offline -> "Not saved"; online -> the web path
 *   web, refused { error } with the server's words
 *
 * `refresh: false` (opt-in) skips the re-read after a successful PATCH, for a
 * caller that writes many products and re-reads ONCE at the end itself
 * (Set GST rates). Every other caller passes nothing and still re-reads after
 * each save.
 */
export async function updateProductRow(deps, id, updates = {}, { refresh = true } = {}) {
  const {
    tenantId, isElectron, restUpdate, isOfflineError, queueFirst, queueAfterTransportFailure, upsertCachedRow, applyLocal, refetch,
  } = deps;
  // Strip immutable / server-managed columns so Postgres never rejects the UPDATE
  const { id: _id, tenant_id: _tid, created_at: _ca, updated_at: _ua, ...safeUpdates } = updates;
  // Desktop offline-first: queue + cache immediately.
  if (isElectron()) {
    const payload = { ...safeUpdates, id, tenant_id: tenantId };
    const q = await queueFirst({ table: 'products', type: 'update', payload }, 'updateProduct');
    if (q.stop) return q.stop;
    if (q.queued) {
      await upsertCachedRow('products', payload);
      applyLocal(id, safeUpdates);
      return { error: null, queued: true };
    }
  }
  const { error } = await restUpdate('products', safeUpdates, { id, tenant_id: tenantId });
  if (!error) {
    if (refresh) refetch().catch(e => console.error('update product refetch error:', e));
    return { error: null };
  }
  const payload = { ...safeUpdates, id, tenant_id: tenantId };
  if (isOfflineError(error) && await queueAfterTransportFailure({ table: 'products', type: 'update', payload }, 'updateProduct')) {
    await upsertCachedRow('products', payload);
    applyLocal(id, safeUpdates);
    return { error: null, queued: true };
  }
  return { error };
}

/**
 * Re-read the product list and say whether it worked. The hook's own re-read
 * cannot: on the web a failed read comes back as an empty list with no error
 * (hookAdapter.readCacheThenRevalidate), which would blank the screen. Here a
 * failure leaves the list as it is and hands back the real reason.
 */
export async function rereadProducts({ readAll, setRows }) {
  try {
    const res = await readAll();
    if (res?.error) return { error: res.error };
    setRows(Array.isArray(res?.data) ? res.data : []);
    return { error: null };
  } catch (error) {
    return { error };
  }
}
