import { describe, expect, it } from 'vitest';
import { addPaid, billMoney, payRest, unplacedPayment } from './saveBill';

/** The rest of "Paid now" (payRest): the same money of a line is one payment to the server. */
const RICE = { id: 'PUR-1', payment_type: 'CREDIT', total_amount: 100, paid_amount: 0 };
const SALT = { id: 'PUR-2', payment_type: 'CREDIT', total_amount: 20, paid_amount: 0 };
const header = { paid_now: '110' };
const serverOf = () => {
  const s = { rows: new Map(), answer: null };
  s.client = { from: (table) => ({ select: () => ({ eq: (_c, id) => ({ maybeSingle: async () => ({ data: table === 'supplier_payments' && s.rows.has(id) ? { id } : null, error: null }) }) }) }) };
  s.pay = async ({ purchaseId, amount, attemptId }) => {
    if (s.answer === 'refused') return { error: { code: 'P0001', message: 'no' } };
    if (s.rows.has(attemptId)) return { error: { code: 'P0001', message: 'That is more than this bill still owes' } };
    s.rows.set(attemptId, [purchaseId, amount]);
    return s.answer === 'lost' ? { error: { message: 'Failed to fetch' } } : { success: true };
  };
  return s;
};
const go = (s, ids, payloads = [RICE, SALT]) => payRest(unplacedPayment(payloads, header), { payloads, ids, pay: s.pay, client: s.client });

describe('payRest', () => {
  it('one payment a line, and the lines then count it: nothing is left to pay', async () => {
    const s = serverOf();
    const { paid, error } = await go(s, new Map());
    expect(error).toBeNull();
    expect([...s.rows.values()]).toEqual([['PUR-1', 100], ['PUR-2', 10]]);
    const after = [RICE, SALT].map((p) => addPaid(p, paid));
    expect(billMoney(after)).toEqual({ total: 120, paid: 110, owed: 10 });
    expect(unplacedPayment(after, header)).toEqual([]);
  });

  it('asked for again, as if nothing was remembered: the same ids, so no second payment', async () => {
    const s = serverOf(); const ids = new Map();
    await go(s, ids);
    const { paid, error } = await go(s, ids);
    expect(error).toBeNull();
    expect(paid).toHaveLength(2);
    expect(s.rows.size).toBe(2);
  });

  it('no answer: not counted as paid; asked for again it is found, not paid twice', async () => {
    const s = serverOf(); const ids = new Map(); s.answer = 'lost';
    expect(await go(s, ids, [RICE])).toEqual({ paid: [], error: { message: 'Failed to fetch' } });
    s.answer = null;
    expect(await go(s, ids, [RICE])).toEqual({ paid: [{ purchaseId: 'PUR-1', amount: 100 }], error: null });
    expect(s.rows.size).toBe(1);
  });

  it('refused: said, stopped there and not counted', async () => {
    const s = serverOf(); s.answer = 'refused';
    expect(await go(s, new Map())).toEqual({ paid: [], error: { code: 'P0001', message: 'no' } });
  });

  it('more money for the same line later is another payment', async () => {
    const s = serverOf(); const ids = new Map(); const small = { paid_now: '30' };
    const first = await payRest(unplacedPayment([RICE], small), { payloads: [RICE], ids, pay: s.pay, client: s.client });
    await go(s, ids, [addPaid(RICE, first.paid)]);
    expect([...s.rows.values()]).toEqual([['PUR-1', 30], ['PUR-1', 70]]);
  });

  it('a line with no payment keeps its payload as it was sent', () => {
    expect(addPaid(RICE, [{ purchaseId: 'PUR-2', amount: 5 }])).toBe(RICE);
    expect(addPaid(RICE)).toBe(RICE);
  });
});
