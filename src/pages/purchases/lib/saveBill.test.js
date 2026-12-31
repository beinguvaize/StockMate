import { describe, expect, it } from 'vitest';
import { billPaymentFailure } from './billEditPayment';
import { addPaid, billMoney, payRest, unplacedPayment } from './saveBill';

/** The rest of "Paid now" (payRest): the same money of a line is one payment to the server. */
const RICE = { id: 'PUR-1', payment_type: 'CREDIT', total_amount: 100, paid_amount: 0 };
const SALT = { id: 'PUR-2', payment_type: 'CREDIT', total_amount: 20, paid_amount: 0 };
const header = { paid_now: '110' };
const taken = { code: '23505', message: 'duplicate key value violates unique constraint "supplier_payments_pkey"' };
const serverOf = () => {
  const s = { rows: new Map(), answer: null };
  s.client = { from: (table) => ({ select: () => ({ eq: (_c, id) => ({ maybeSingle: async () => (s.unread ? { data: null, error: { message: 'no' } }
    : { data: table === 'supplier_payments' && s.rows.has(id) ? { id, amount: s.rows.get(id)[1], purchase_id: s.rows.get(id)[0], deleted_at: s.deleted ? '2026-12-25' : null } : null, error: null }) }) }) }) };
  s.pay = async ({ purchaseId, amount, attemptId }) => {
    if (s.answer === 'refused') return { error: { code: 'P0001', message: 'no' } };
    if (s.answer === 'twice' || s.answer === 'twice, all of it') {
      s.rows.set(attemptId, [purchaseId, amount]);
      return { error: s.answer === 'twice' ? taken : { code: 'P0001', message: 'That is more than this bill still owes: 0 due, 100 offered.' } };
    }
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

  it('one request that reached the server twice: "the id is taken" or "owes less" is our own payment, and it counts', async () => {
    for (const answer of ['twice', 'twice, all of it']) {
      const s = serverOf(); s.answer = answer;
      const { paid, error } = await go(s, new Map());
      expect(error).toBeNull();
      expect(paid).toEqual([{ purchaseId: 'PUR-1', amount: 100 }, { purchaseId: 'PUR-2', amount: 10 }]);
      expect(s.rows.size).toBe(2);
    }
  });

  it('the id is taken and the payment cannot be read: it may have been recorded, and no constraint is named', async () => {
    const s = serverOf(); s.answer = 'twice'; s.unread = true;
    const { paid, error } = await go(s, new Map(), [RICE]);
    expect(paid).toEqual([]);
    const f = billPaymentFailure(error, { amount: 100 });
    expect(f.maySaved).toBe(true);
    expect(f.text).toMatch(/It may have been recorded/);
    expect(f.text).not.toMatch(/duplicate|pkey|constraint|not recorded/);
  });

  it('sent before, refused now and not readable: also "may have been recorded"', async () => {
    const s = serverOf(); const ids = new Map(); s.answer = 'lost';
    await go(s, ids, [RICE]);
    s.answer = 'refused'; s.unread = true;
    expect(billPaymentFailure((await go(s, ids, [RICE])).error).maySaved).toBe(true);
  });

  it('arrived twice, "owes less" and the payment cannot be read: 70 of 120 is recorded, and the page does not say it is not', async () => {
    const s = serverOf(); s.answer = 'twice, all of it'; s.unread = true;
    const line = { ...RICE, total_amount: 120 };
    const { paid, error } = await payRest([{ purchaseId: 'PUR-1', amount: 70 }], { payloads: [line], ids: new Map(), pay: s.pay, client: s.client });
    expect([...s.rows.values()]).toEqual([['PUR-1', 70]]);
    expect(paid).toEqual([]);
    const f = billPaymentFailure(error, { amount: 70 });
    expect(f.maySaved).toBe(true);
    expect(f.text).toMatch(/could not be confirmed/);
    expect(f.text).not.toMatch(/not recorded|refused/);
  });

  it('any other refusal, and the lookup gives no answer: also "could not be confirmed"; asked for again it keeps its id', async () => {
    const s = serverOf(); const ids = new Map(); s.answer = 'refused'; s.unread = true;
    const f = billPaymentFailure((await go(s, ids, [RICE])).error, { amount: 100 });
    expect(f.maySaved).toBe(true);
    expect(f.text).not.toMatch(/not recorded/);
    expect(ids.size).toBe(1);
  });

  it('the id stands for a payment of another bill: it never counts as ours, and the next try has a new id', async () => {
    for (const refusal of [taken, { code: 'P0001', message: 'That is more than this bill still owes' }]) {
      const s = serverOf(); const ids = new Map();
      const pay = async ({ attemptId }) => { s.rows.set(attemptId, ['PUR-9', 100]); return { error: refusal }; };
      const { paid, error } = await payRest([{ purchaseId: 'PUR-1', amount: 100 }], { payloads: [RICE], ids, pay, client: s.client });
      expect(paid).toEqual([]);
      const f = billPaymentFailure(error, { amount: 100 });
      expect(f.maySaved).toBe(false);
      expect(f.text).not.toMatch(/deleted since|duplicate|pkey|constraint/);
      expect(ids.size).toBe(0);
    }
  });

  it('the id is taken and no payment is shown: not called deleted, and the next try has a new id', async () => {
    const s = serverOf(); const ids = new Map();
    const { paid, error } = await payRest([{ purchaseId: 'PUR-1', amount: 100 }], { payloads: [RICE], ids, pay: async () => ({ error: taken }), client: s.client });
    expect(paid).toEqual([]);
    const f = billPaymentFailure(error, { amount: 100 });
    expect(f.text).toMatch(/another payment under the same number/);
    expect(f.text).not.toMatch(/deleted since|duplicate|pkey|constraint/);
    expect(ids.size).toBe(0);
  });

  it('the id is taken by a payment deleted since: said in words, and the next try has a new id', async () => {
    const s = serverOf(); const ids = new Map(); s.answer = 'twice'; s.deleted = true;
    const f = billPaymentFailure((await go(s, ids, [RICE])).error, { amount: 100 });
    expect(f.text).toMatch(/deleted since/);
    expect(f.text).not.toMatch(/duplicate|pkey|constraint/);
    expect(ids.size).toBe(0);
  });

  it('another amount was recorded with that id: that amount counts, and the rest is a payment of its own', async () => {
    const s = serverOf(); const ids = new Map(); s.answer = 'lost';
    await payRest([{ purchaseId: 'PUR-1', amount: 50 }], { payloads: [RICE], ids, pay: s.pay, client: s.client });
    s.answer = null;
    const { paid, error } = await go(s, ids, [RICE]);
    expect(error).toBeNull();
    expect(paid).toEqual([{ purchaseId: 'PUR-1', amount: 50 }, { purchaseId: 'PUR-1', amount: 50 }]);
    expect([...s.rows.values()]).toEqual([['PUR-1', 50], ['PUR-1', 50]]);
    expect(billMoney([addPaid(RICE, paid)]).paid).toBe(100);
  });

  it('a line with no payment keeps its payload as it was sent', () => {
    expect(addPaid(RICE, [{ purchaseId: 'PUR-2', amount: 5 }])).toBe(RICE);
    expect(addPaid(RICE)).toBe(RICE);
  });
});
