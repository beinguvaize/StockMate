import { describe, it, expect, vi } from 'vitest';

vi.mock('./supabase', () => ({ supabase: {} }));
const { startCheckout, confirmPayment, onlinePaymentAvailable } = await import('./razorpayCheckout');
const { onlinePaymentSwitchedOff, canBuyPlan, rupeesText, quoteChanged, notAppliedText, refundNoteText } = await import('./billing');

const created = { ok: true, status: 200, data: { order_id: 'order_A', amount: 299900, currency: 'INR', key_id: 'rzp_test_x' } };

/** A fake Razorpay constructor; `script(opts, events)` plays the customer. */
const fakeRazorpay = (script) => function Razorpay(opts) {
  const events = {};
  this.on = (name, fn) => { events[name] = fn; };
  this.open = () => setTimeout(() => script(opts, events), 0);
  fakeRazorpay.last = opts;
};

describe('flag and who may pay', () => {
  it('VITE_ONLINE_PAYMENT=off is a kill switch; anything else defers to the server', () => {
    expect(onlinePaymentSwitchedOff({ VITE_ONLINE_PAYMENT: 'off' })).toBe(true);
    expect(onlinePaymentSwitchedOff({ VITE_ONLINE_PAYMENT: 'on' })).toBe(false);
    expect(onlinePaymentSwitchedOff({})).toBe(false);
  });
  it('the Pay button needs the server to say yes for this shop', async () => {
    const yes = vi.fn(async () => ({ ok: true, status: 200, data: { online_payment_available: true } }));
    expect(await onlinePaymentAvailable({ call: yes })).toBe(true);
    expect(yes).toHaveBeenCalledWith('create-order', { action: 'availability' });
    expect(await onlinePaymentAvailable({ call: async () => ({ ok: true, status: 200, data: { online_payment_available: false } }) })).toBe(false);
    expect(await onlinePaymentAvailable({ call: async () => ({ ok: false, status: 404, data: {} }) })).toBe(false);
    expect(await onlinePaymentAvailable({ call: async () => ({ ok: false, status: 0, network: true, data: {} }) })).toBe(false);
    expect(await onlinePaymentAvailable({ call: async () => ({ ok: true, status: 200, data: { online_payment_available: 'yes' } }) })).toBe(false);
  });
  it('only an OWNER may pay', () => {
    expect(canBuyPlan(['OWNER'])).toBe(true);
    expect(canBuyPlan(['OWNER', 'STAFF'])).toBe(true);
    expect(canBuyPlan(['STAFF'])).toBe(false);
    expect(canBuyPlan(['ADMIN'])).toBe(false);
    expect(canBuyPlan(undefined)).toBe(false);
  });
  it('rupeesText', () => expect(rupeesText(299900)).toBe('₹2,999.00'));
});

describe('startCheckout', () => {
  it('sends only the plan key; opens Razorpay with the server key_id and order', async () => {
    const call = vi.fn(async () => created);
    const r = await startCheckout('PRO', {
      call, loadScript: async () => fakeRazorpay((o) => o.modal.ondismiss()),
    });
    expect(call).toHaveBeenCalledWith('create-order', { plan: 'PRO' });
    expect(fakeRazorpay.last).toMatchObject({ key: 'rzp_test_x', order_id: 'order_A', amount: 299900, currency: 'INR' });
    expect(r).toEqual({ status: 'cancelled' });
  });

  it('dismiss after a failure reports Razorpay\'s reason', async () => {
    const r = await startCheckout('PRO', {
      call: async () => created,
      loadScript: async () => fakeRazorpay((o, ev) => {
        ev['payment.failed']({ error: { code: 'BAD_REQUEST_ERROR', reason: 'payment_failed', description: 'Your bank declined the payment.' } });
        o.modal.ondismiss();
      }),
    });
    expect(r).toEqual({ status: 'failed', reason: 'payment_failed', message: 'Your bank declined the payment.' });
  });

  it('success -> confirming stage, verify, then the plan is refreshed', async () => {
    const stages = [];
    const refreshPlan = vi.fn(async () => {});
    const confirm = vi.fn(async () => ({ status: 'paid', plan: 'PRO', periodEnd: '2027-12-10' }));
    const r = await startCheckout('PRO', {
      call: async () => created, onStage: (s) => stages.push(s), refreshPlan, confirm,
      loadScript: async () => fakeRazorpay((o) => o.handler({ razorpay_order_id: 'order_A', razorpay_payment_id: 'pay_B', razorpay_signature: 's' })),
    });
    expect(r.status).toBe('paid');
    expect(stages).toEqual(['starting', 'open', 'confirming']);
    expect(confirm).toHaveBeenCalledWith({ razorpay_order_id: 'order_A', razorpay_payment_id: 'pay_B', razorpay_signature: 's' });
    expect(refreshPlan).toHaveBeenCalledTimes(1);
  });

  it('create-order refused -> error with the server\'s plain message, Razorpay never opens', async () => {
    const loadScript = vi.fn();
    const r = await startCheckout('PRO', {
      call: async () => ({ ok: false, status: 403, data: { error: 'not_owner', message: 'Only the shop owner can buy a plan.' } }),
      loadScript,
    });
    expect(r).toMatchObject({ status: 'error', reason: 'not_owner', message: 'Only the shop owner can buy a plan.' });
    expect(loadScript).not.toHaveBeenCalled();
  });

  it('checkout.js blocked -> error, not a crash', async () => {
    const r = await startCheckout('PRO', { call: async () => created, loadScript: async () => { throw new Error('script_blocked'); } });
    expect(r.status).toBe('error');
  });
});

describe('confirmPayment never says "not paid" on an unconfirmed result', () => {
  const resp = { razorpay_order_id: 'order_A', razorpay_payment_id: 'pay_B', razorpay_signature: 's' };
  const sleep = async () => {};

  it('network failures are retried, then the order row is read; the webhook may have granted it', async () => {
    const call = vi.fn(async () => ({ ok: false, status: 0, network: true, data: {} }));
    let reads = 0;
    const readOrder = async () => (++reads >= 2 ? { status: 'paid', plan: 'PRO', period_end: 'x' } : { status: 'created' });
    const r = await confirmPayment(resp, { call, readOrder, sleep });
    expect(r).toEqual({ status: 'paid', plan: 'PRO', periodEnd: 'x' });
    expect(call).toHaveBeenCalledTimes(2);
  });

  it('still nothing after every retry -> unconfirmed, with a message that does not say "not paid"', async () => {
    const call = vi.fn(async () => ({ ok: false, status: 502, network: false, data: { status: 'unconfirmed' } }));
    const r = await confirmPayment(resp, { call, readOrder: async () => { throw new Error('offline'); }, sleep });
    expect(r.status).toBe('unconfirmed');
    expect(call).toHaveBeenCalledTimes(4);
    expect(r.message.toLowerCase()).not.toMatch(/not paid|failed/);
  });

  it('a definite 4xx is not retried but still reported as unconfirmed', async () => {
    const call = vi.fn(async () => ({ ok: false, status: 400, network: false, data: { error: 'bad_signature' } }));
    const r = await confirmPayment(resp, { call, readOrder: async () => null, sleep });
    expect(call).toHaveBeenCalledTimes(1);
    expect(r).toMatchObject({ status: 'unconfirmed', reason: 'bad_signature' });
  });

  it('verify ok -> paid at once', async () => {
    const r = await confirmPayment(resp, { call: async () => ({ ok: true, status: 200, data: { ok: true, plan: 'GROWTH', period_end: 'y' } }), readOrder: async () => null, sleep });
    expect(r).toEqual({ status: 'paid', plan: 'GROWTH', periodEnd: 'y' });
  });
});

describe('plan change RPCs (20270181)', () => {
  it('getPlanQuote asks get_plan_quote for the plan and throws the error, never a guess', async () => {
    const { getPlanQuote, setPlanAfterPeriod } = await import('./razorpayCheckout');
    const calls = [];
    const ok = { rpc: async (fn, args) => { calls.push([fn, args]); return { data: { kind: 'upgrade', amount_paise: 50100 }, error: null }; } };
    expect(await getPlanQuote('PRO', { client: ok })).toEqual({ kind: 'upgrade', amount_paise: 50100 });
    expect(calls[0]).toEqual(['get_plan_quote', { p_plan: 'PRO' }]);
    const bad = { rpc: async () => ({ data: null, error: new Error('Only the shop owner can buy or change a plan.') }) };
    await expect(getPlanQuote('PRO', { client: bad })).rejects.toThrow(/owner/);
    await setPlanAfterPeriod(null, { client: ok });
    expect(calls[1]).toEqual(['set_plan_after_period', { p_plan: null }]);
    await expect(setPlanAfterPeriod('GROWTH', { client: bad })).rejects.toThrow();
  });
});

describe('paid but not applied (20270182)', () => {
  const shown = { kind: 'upgrade', plan: 'PRO', from_plan: 'GROWTH', from_paid_until: '2027-06-10T00:00:00+00:00', amount_paise: 50100, valid_until: '2027-06-10T00:00:00Z' };

  it('quoteChanged: price, kind, plan or the state it was priced on; not the moving one-year date', () => {
    expect(quoteChanged(shown, { ...shown, from_paid_until: '2027-06-10T00:00:00.000Z' })).toBe(false);
    expect(quoteChanged({ ...shown, kind: 'new', valid_until: 'a' }, { ...shown, kind: 'new', valid_until: 'b' })).toBe(false);
    expect(quoteChanged(shown, { ...shown, amount_paise: 50200 })).toBe(true);
    expect(quoteChanged(shown, { ...shown, kind: 'renew' })).toBe(true);
    expect(quoteChanged(shown, { ...shown, from_plan: 'PRO' })).toBe(true);
    expect(quoteChanged(shown, { ...shown, from_paid_until: '2028-06-10T00:00:00Z' })).toBe(true);
    expect(quoteChanged(null, shown)).toBe(false);
  });

  it('startCheckout: create-order priced it differently -> "changed", Razorpay never opens', async () => {
    const loadScript = vi.fn();
    const call = vi.fn(async () => ({ ...created, data: { ...created.data, amount: 299900, quote: { ...shown, kind: 'new', amount_paise: 299900 } } }));
    const r = await startCheckout('PRO', { call, loadScript, expectedQuote: shown });
    expect(r.status).toBe('changed');
    expect(r.quote.amount_paise).toBe(299900);
    expect(r.message).toMatch(/plan changed/);
    expect(loadScript).not.toHaveBeenCalled();
  });

  it('confirmPayment: 409 not_applied -> not_applied with the server message and current plan, no retry', async () => {
    const call = vi.fn(async () => ({ ok: false, status: 409, network: false, data: { error: 'not_applied', reason: 'order_superseded', refund: 'requested', plan: 'PRO', plan_paid_until: '2027-06-10T00:00:00Z', message: 'This payment was not needed.' } }));
    const r = await confirmPayment({ razorpay_order_id: 'o', razorpay_payment_id: 'p', razorpay_signature: 's' }, { call, readOrder: async () => null, sleep: async () => {} });
    expect(r).toMatchObject({ status: 'not_applied', plan: 'PRO', refund: 'requested' });
    expect(call).toHaveBeenCalledTimes(1);
    expect(notAppliedText(r, (p) => (p === 'PRO' ? 'Pro' : p))).toBe('This payment was not needed. You are on Pro, paid until 10 Jun 2027.');
  });

  it('refundNoteText: plain words, nothing once processed', () => {
    expect(refundNoteText([])).toBe(null);
    expect(refundNoteText([{ amount_paise: 299900, status: 'processed' }])).toBe(null);
    expect(refundNoteText([{ amount_paise: 299900, status: 'requested' }]))
      .toBe('A payment of ₹2,999 was not needed because your plan had already changed. It is being refunded in full to the same payment method.');
    expect(refundNoteText([{ amount_paise: 100, status: 'failed' }, { amount_paise: 200, status: 'pending' }])).toMatch(/^2 payments \(₹3 in all\)/);
    expect(refundNoteText([{ amount_paise: 100, status: 'manual' }])).toMatch(/by hand/);
  });
});
