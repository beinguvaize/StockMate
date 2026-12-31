import { mayHaveCommitted } from '../../../lib/serverReach';

/** The server before 20270284: it does not add the customer itself, so the new id is unknown to it. */
const customerNotThere = (error) => error?.code === '23503' && /invoices_client_id_fkey/.test(error.message || '');

// How long a try waits for the read that says whether the last try's customer was deleted.
const LOOK_MS = 3000;
const inTime = (read) => {
  let timer;
  return Promise.race([read, new Promise((done) => { timer = setTimeout(() => done('unknown'), LOOK_MS); })]).finally(() => clearTimeout(timer));
};

/**
 * "Issue GST invoice" for a customer who is not in the list yet. The server
 * adds the customer together with the invoice (20270284): it is sent the id
 * they will have, and a refusal leaves nobody behind.
 *
 * A server without that says the id is not there. Then the customer is added
 * first and the invoice asked for again. If that is refused, the customer
 * stays and the page says so: only the server could take them out safely, as a
 * bill may have been made for them meanwhile.
 *
 * One bill and customer keep one id over every try, so a lost answer never
 * adds a second one.
 *
 *   form            what the sheet sent
 *   kept            { current } the id of the last try that was not made
 *   newId           () => id
 *   look            async (id) => 'listed' | 'deleted' | 'absent' | 'unknown' (could not be read)
 *   addCustomer     async (id) => error or null
 *   convert         async (clientId) => { error } or the invoice
 *   onLeftBehind    (sure) => void, the customer is there and not on an invoice; not sure:
 *                   adding them got no answer, and they could not be read either
 *
 * Returns the invoice; throws the refusal, at once: a read of the customer comes
 * after it, and is not told when another try has begun meanwhile.
 */
export async function convertWithCustomer({ saleId, form, kept, newId, look, addCustomer, convert, onLeftBehind }) {
  const ask = async (clientId) => {
    try { return await convert(clientId); } catch (error) { return { error }; }
  };
  const isNew = !form.client_id && form.name && form.gstin;
  if (!isNew) {
    const result = await ask(form.client_id || null);
    if (result.error) throw result.error;
    return result;
  }

  const key = JSON.stringify([saleId, form.name, form.gstin]);
  let mine = kept.current?.key === key ? kept.current : null;
  if (mine) mine.tries += 1;
  if (mine?.added) {
    const row = await inTime(look(mine.id));
    if (row === 'listed') mine.sure = true;
    if (row === 'deleted') mine = null;
  }
  if (!mine) mine = { key, id: newId(), added: false, sure: false, tries: 1 };
  kept.current = mine;
  const thisTry = mine.tries;

  let result = await ask(mine.id);
  if (customerNotThere(result.error)) {
    const addError = await addCustomer(mine.id);
    // Already there: an earlier try added them and its answer was lost.
    const there = !addError || addError.code === '23505' || mayHaveCommitted(addError);
    mine.added = there;
    mine.sure = !addError || addError.code === '23505';
    if (there) result = await ask(mine.id);
    // Could not be added: the invoice is made without a customer, as before.
    if (!there || customerNotThere(result.error)) {
      mine.added = false;
      result = await ask(null);
    }
  }
  if (result.error) {
    if (mine.added && !mayHaveCommitted(result.error)) {
      if (mine.sure) onLeftBehind(true);
      else {
        look(mine.id).then((row) => {
          if (kept.current !== mine || mine.tries !== thisTry) return;
          if (row === 'listed' || row === 'unknown') onLeftBehind(row === 'listed');
        });
      }
    }
    throw result.error;
  }
  kept.current = null;
  return result;
}
