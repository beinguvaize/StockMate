import { describe, it, expect } from 'vitest';
import { createResendKeys, salePaymentKey, sendSalePayment } from './resendKeys';

const counter = () => { let n = 0; return () => `op-${++n}`; };

describe('createResendKeys', () => {
  it('gives the same id to every try of one action until it is confirmed', () => {
    const keys = createResendKeys(counter());
    const k = salePaymentKey('S-1', 30);
    expect(keys.take(k)).toBe('op-1');
    expect(keys.take(k)).toBe('op-1');          // retry after an error: same id
    keys.done(k);
    expect(keys.take(k)).toBe('op-2');          // a new payment of the same amount
  });

  it('keeps different actions apart', () => {
    const keys = createResendKeys(counter());
    expect(keys.take(salePaymentKey('S-1', 30))).toBe('op-1');
    expect(keys.take(salePaymentKey('S-1', 40))).toBe('op-2');
    expect(keys.take(salePaymentKey('S-2', 30))).toBe('op-3');
  });

  it('treats "30" and 30 as the same amount', () => {
    expect(salePaymentKey('S-1', '30')).toBe(salePaymentKey('S-1', 30));
  });

  it('makes uuids by default', () => {
    expect(createResendKeys().take('x')).toMatch(/^[0-9a-f-]{36}$/);
  });
});

describe('sendSalePayment', () => {
  it('resends the same op id after a failed try, and a fresh one after a confirmed payment', async () => {
    const calls = [];
    const answers = [{ error: new Error('Failed to fetch') }, { data: {}, error: null }, { data: {}, error: null }];
    const rpc = async (fn, params) => { calls.push([fn, params]); return answers.shift(); };
    const keys = createResendKeys(counter());
    const pay = { saleId: 'S-1', amount: 30, tenantId: 't1' };

    expect((await sendSalePayment(rpc, keys, pay)).error).toBeTruthy();
    await sendSalePayment(rpc, keys, pay);          // the cashier presses Pay again
    await sendSalePayment(rpc, keys, pay);          // a second, real payment

    expect(calls.map(([fn]) => fn)).toEqual(['settle_sale_payment', 'settle_sale_payment', 'settle_sale_payment']);
    expect(calls[0][1]).toEqual({ p_sale_id: 'S-1', p_amount: 30, p_tenant_id: 't1', p_op_id: 'op-1' });
    expect(calls[1][1].p_op_id).toBe('op-1');
    expect(calls[2][1].p_op_id).toBe('op-2');
  });
});

describe('stockAdjustKey', () => {
  it('is the same for the same adjustment and differs when anything changes', async () => {
    const { stockAdjustKey, createResendKeys } = await import('./resendKeys');
    const a = { productId: 'P1', locationId: 'L1', delta: 5, reason: 'count', unitCost: 10 };
    expect(stockAdjustKey(a)).toBe(stockAdjustKey({ ...a }));
    expect(stockAdjustKey(a)).not.toBe(stockAdjustKey({ ...a, delta: 6 }));
    expect(stockAdjustKey(a)).not.toBe(stockAdjustKey({ ...a, locationId: 'L2' }));
    expect(stockAdjustKey(a)).not.toBe(stockAdjustKey({ ...a, reason: 'damage' }));

    // A failed try keeps its id for the next press; a confirmed one retires it.
    let n = 0;
    const keys = createResendKeys(() => `id-${++n}`);
    const first = keys.take(stockAdjustKey(a));
    expect(keys.take(stockAdjustKey(a))).toBe(first);
    keys.done(stockAdjustKey(a));
    expect(keys.take(stockAdjustKey(a))).not.toBe(first);
  });
});
