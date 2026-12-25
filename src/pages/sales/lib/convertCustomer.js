import { mayHaveCommitted } from '../../../lib/serverReach';

/**
 * "Issue GST invoice" for a customer who is not in the list yet: the customer
 * is added first, so the invoice can name them, then the invoice is asked for.
 * When the server refuses the invoice, the customer added for it is taken out
 * again. When it may have gone through (no answer), the customer stays, because
 * the invoice may name them, and the next try of the same bill uses them again.
 *
 *   form            what the sheet sent
 *   kept            { current } holding a customer left from a try with no answer
 *   addCustomer     async (form) => id, or null when they could not be added
 *   removeCustomer  async (id) => error or null
 *   convert         async (clientId) => { error } or the invoice
 *   onLeftBehind    (error) => void, the customer could not be taken out
 *
 * Returns the invoice; throws the refusal.
 */
export async function convertWithCustomer({ saleId, form, kept, addCustomer, removeCustomer, convert, onLeftBehind }) {
  let clientId = form.client_id || null;
  let added = null;
  const key = JSON.stringify([saleId, form.name, form.gstin]);
  if (!clientId && form.name && form.gstin) {
    if (kept.current?.key === key) clientId = kept.current.id;
    else {
      added = await addCustomer(form);
      clientId = added;
    }
  }
  const takeOut = async () => {
    if (!added) return;
    let error;
    try { error = await removeCustomer(added); } catch (e) { error = e; }
    if (error) onLeftBehind(error);
  };

  let result;
  try { result = await convert(clientId); } catch (e) { result = { error: e }; }
  if (result.error) {
    if (!mayHaveCommitted(result.error)) await takeOut();
    else if (added) kept.current = { key, id: added };
    throw result.error;
  }
  // The bill had its invoice already, so this one was not used. (A kept one may
  // be on it: that try may have made the invoice.)
  if (result.already_existed) await takeOut();
  kept.current = null;
  return result;
}
