/**
 * Does the server have this bill, payment, expense or product? Asked before a refused entry is discarded (lib/discardRefused).
 *
 *   { is: 'there', row }   it does
 *   { is: 'absent' }       it does not, and this sign-in would have seen it
 *   throws                 anything else, with the words to show
 *
 * The server answers "no rows" too when nobody is signed in, when the sign-in is another shop's and when the rows are
 * hidden from it. So no rows counts only when the server takes this sign-in for this shop before and after the read
 * (the rows are given out by exactly that), and then shows at least one other row of the same list.
 */
import { isTransportFailure, withTimeLimit } from './writeOutcome';

const LISTS = {
  bill: { table: 'sales', columns: 'id, "totalAmount", bill_no, deleted_at, voided_at', one: 'bill' },
  payment: { table: 'client_payments', columns: 'id, amount, deleted_at', one: 'payment' },
  expense: { table: 'expenses', columns: 'id, amount, deleted_at', one: 'expense' },
  product: { table: 'products', columns: 'id, name, deleted_at', one: 'product' },
};
const say = (words) => Object.assign(new Error(words), { said: true });

export async function askServerHas(client, tenantId, kind, id) {
  const { table, columns, one } = LISTS[kind];
  const read = async (query) => {
    const { data, error } = await withTimeLimit(query);
    if (error) throw error;
    return data;
  };
  const rows = async (query) => {
    const data = await read(query);
    if (!Array.isArray(data)) throw say('the server did not answer');
    return data;
  };
  const signedIn = async () => {
    if (await read(client.rpc('current_tenant_id')) !== tenantId) throw say("the server does not take this sign-in for this shop's. Sign in again");
  };
  try {
    await signedIn();
    const [row] = await rows(client.from(table).select(columns).eq('tenant_id', tenantId).eq('id', id).limit(1));
    if (row) return { is: 'there', row };
    await signedIn();
    const others = await rows(client.from(table).select('id').eq('tenant_id', tenantId).limit(1));
    if (!others.length) {
      throw say(`the server shows no ${one}s of this shop at all to this sign-in, so it cannot be sure. Is this the first ${one} of the shop? `
        + `Save another ${one}, then discard this one. Or correct the reason and press Retry`);
    }
    return { is: 'absent' };
  } catch (err) {
    console.error(`[discard] the server could not be asked for the ${kind}:`, err);
    if (err?.said) throw err;
    throw say(isTransportFailure(err) ? 'the server did not answer' : `the server could not be asked: ${err?.message || err}`);
  }
}
