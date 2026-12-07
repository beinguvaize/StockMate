/**
 * Where a sale goes, and what may be said about it afterwards.
 * ==========================================================================
 *
 * useSales.placeSale's write decision, as a plain function so every branch is
 * testable without a browser. The money in the payload is not touched here:
 * this only decides queue vs send and names the outcome.
 *
 *   desktop, queued          the sale + its follow-up ops are on disk (one
 *                            IndexedDB transaction, read back)     -> 'queued'
 *   desktop, local failed,   nothing stored, nothing sent: "Not saved"
 *     offline                                                      -> 'notSaved'
 *   desktop, local failed,   sent to the server instead; the server's answer
 *     online                 is what gets reported                 -> below
 *   server ok                                                      -> 'sent'
 *   server refused           REJECTED, its own words               -> 'rejected'
 *   connection dropped,      kept for replay (same id, so the server's replay
 *     queued                 guard covers it if it did commit)     -> 'queuedAfterDrop'
 *   connection dropped,      the server MAY have it: never "Not saved"
 *     not queued                                                   -> 'unconfirmed'
 */
export async function sendSale(deps, { id, rpcParams, saleOps }) {
  const { isElectron, queueFirst, queueAfterTransportFailure, restRpc, isOfflineError } = deps;

  if (isElectron()) {
    const q = await queueFirst(saleOps, `placeSale ${id}`);
    if (q.stop) return { kind: 'notSaved', stop: q.stop };
    if (q.queued) return { kind: 'queued' };
    // Local write failed while online: fall through to the server.
  }

  const { error } = await restRpc('process_sale', rpcParams);
  if (!error) return { kind: 'sent' };

  if (isOfflineError(error)) {
    if (await queueAfterTransportFailure(saleOps, `placeSale ${id}`)) return { kind: 'queuedAfterDrop' };
    console.error('placeSale: server unreachable and not queued:', error);
    return { kind: 'unconfirmed', error };
  }
  console.error('placeSale RPC Error:', error);
  return { kind: 'rejected', error };
}
