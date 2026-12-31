/**
 * Did process_sale write this bill's automatic invoice ('INV-' + sale id)?
 *
 * The server writes it for every bill of a named client (20270176): a credit
 * bill as always, and now a bill paid in full too (PAID). Before that
 * migration only a bill with money still owed got one. The sales page asks
 * so it never writes a second invoice for the same bill (a client statement
 * would bill both), whichever of the web and the migration goes live first.
 *
 *   hasClient  the bill names a client (not walk-in)
 *   owes       money is still owed on it
 *   queued     the sale is waiting on the device, not on the server yet
 *   probe      async () => true / false: is 'INV-' + id on the server?
 *              Throws when the read fails.
 *
 * A bill with money owed: yes, as before. A queued bill: the rule as it was
 * (the offline sale path is unchanged). A paid bill of a named client: the
 * server is asked. A failed read counts as yes: once the migration is on the
 * server always writes it, and a duplicate invoice is the worse mistake.
 */
export async function serverWroteInvoice({ hasClient, owes, queued, probe }) {
  if (!hasClient) return false;
  if (owes) return true;
  if (queued || typeof probe !== 'function') return false;
  try {
    return Boolean(await probe());
  } catch (err) {
    console.error('[sale] could not check for the bill\'s invoice:', err);
    return true;
  }
}
