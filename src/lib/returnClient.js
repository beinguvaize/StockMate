/**
 * Which client a sales return belongs to.
 *
 * A sale files its client in `shopId` (every sale writer does; `customerInfo.id`
 * is only a fallback for a sale saved with no shopId). The return form used to
 * read `sale.clientId`, a field sales rows do not have, so a return on a
 * client's bill was saved with no client. The books then treat it as cash
 * handed back (Cr Cash) instead of credit on the client's account
 * (Cr Receivables), and it never reaches the client's balance.
 *
 * Only an id that is a client of the shop counts: a `shopId` that is not in
 * the client list (a walk-in) stays a walk-in return. When the list has not
 * loaded there is nothing to check against, so the bill's own id is kept
 * rather than silently turning a client's return into a walk-in one.
 */
export function returnClientOf(sale, clients) {
  if (!sale) return { id: null, name: null };
  const raw = sale.shopId || sale.customerInfo?.id || sale.clientId || sale.client_id || null;
  if (!raw) return { id: null, name: null };
  const fallbackName = sale.customerInfo?.name || sale.clientName || null;
  if (!Array.isArray(clients)) return { id: raw, name: fallbackName };
  const hit = clients.find((c) => c && c.id === raw && !c.deleted_at);
  return hit ? { id: hit.id, name: hit.name || fallbackName } : { id: null, name: null };
}
