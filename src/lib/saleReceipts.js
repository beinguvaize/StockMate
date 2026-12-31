/**
 * The cash-book rows of these bills: every one, or a throw. Ids go in groups so
 * the request address stays under 6,000 characters (as many ids as fit, so a big
 * client costs a handful of requests), and each group is read a page at a time (the
 * server answers 1,000 rows a request). Part of the receipts is never returned:
 * a bill with only some of its receipts would show less paid than it was.
 */
import { fetchAllPages } from './fetchAllPages';
import { inPageOrder } from './pageOrder';

// What the ids may take of the address; the rest of it is about 300.
const ID_ROOM = 5500;

// An id's length in the address: itself, a comma (%2C), and quotes (%22 twice)
// when it holds a character the filter would read as its own.
const inAddress = (id) => encodeURIComponent(id).length + 3 + (/[,()]/.test(id) ? 6 : 0);

function groupsThatFit(ids) {
  const groups = [];
  let used = Infinity;
  for (const id of ids) {
    const size = inAddress(String(id));
    if (used + size > ID_ROOM) { groups.push([]); used = 0; }
    groups[groups.length - 1].push(id);
    used += size;
  }
  return groups;
}

// Groups asked for at the same time: a customer with thousands of bills has
// dozens of groups, and one after another they add up.
const AT_ONCE = 4;

export async function readSaleReceipts(client, tenantId, saleIds) {
  const groups = groupsThatFit(saleIds);
  const read = [];
  let next = 0;
  const worker = async () => {
    while (next < groups.length) {
      const n = next++;
      const { data, error, complete } = await fetchAllPages(() => inPageOrder(client.from('account_transactions')
        .select('id, tenant_id, date, direction, amount, mode, ref_type, ref_id, note')
        .eq('tenant_id', tenantId).eq('ref_type', 'SALE').in('ref_id', groups[n]), 'account_transactions'), { label: 'sale receipts' });
      if (error) { next = groups.length; throw error; } // no group is asked for after a failure
      if (!complete) { next = groups.length; throw new Error('too many receipts to read'); }
      read[n] = data;
    }
  };
  await Promise.all(Array.from({ length: Math.min(AT_ONCE, groups.length) }, worker));
  return read.flat();
}
