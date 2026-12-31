import { describe, it, expect, vi, beforeEach } from 'vitest';

vi.mock('./supabase', () => ({ supabase: {}, restRpc: vi.fn() }));

const api = await import('./clientRefundApi');
const T = '00000000-0000-0000-0000-0000000000aa';

describe('refund server calls', () => {
  beforeEach(() => api.__resetCanRefundCache());

  it('pay back credit sends the form\'s id and every named argument', async () => {
    const rpc = vi.fn(async () => ({ data: { duplicate: false, refund_id: 'RFD-1', amount: 500, method: 'UPI', credit_left: 1000 }, error: null }));
    const out = await api.refundClientCredit({ id: 'RFD-1', tenantId: T, clientId: 'C1', amount: 500, method: 'UPI', date: '2026-12-13', notes: 'x' }, rpc);
    expect(rpc).toHaveBeenCalledWith('refund_client_credit', {
      p_id: 'RFD-1', p_tenant_id: T, p_client_id: 'C1', p_amount: 500, p_method: 'UPI', p_date: '2026-12-13', p_account_id: null, p_notes: 'x',
    });
    expect(out).toMatchObject({ success: true, refund_id: 'RFD-1', credit_left: 1000 });
  });

  it('no id: nothing is sent', async () => {
    const rpc = vi.fn();
    const out = await api.refundClientCredit({ id: null, tenantId: T, clientId: 'C1', amount: 1, method: 'CASH' }, rpc);
    expect(out.error).toBeTruthy();
    expect(rpc).not.toHaveBeenCalled();
  });

  it('a refusal is handed back as it came, hint and all (never swallowed)', async () => {
    const e = Object.assign(new Error('Only the shop owner can delete a refund.'), { hint: 'REFUND_DELETE_OWNER_ONLY' });
    const spy = vi.spyOn(console, 'error').mockImplementation(() => {});
    const out = await api.deleteClientRefund({ tenantId: T, refundId: 'RFD-1' }, async () => ({ data: null, error: e }));
    expect(out.error).toBe(e);
    expect(spy).toHaveBeenCalled();
    spy.mockRestore();
  });

  it('a thrown transport error comes back as the error (unconfirmed upstream)', async () => {
    const spy = vi.spyOn(console, 'error').mockImplementation(() => {});
    const out = await api.deleteClientRefund({ tenantId: T, refundId: 'RFD-1' }, async () => { throw new TypeError('Failed to fetch'); });
    expect(out.error).toBeInstanceOf(TypeError);
    spy.mockRestore();
  });

  it('the limit: with the unsaved return\'s value, and without', async () => {
    const rpc = vi.fn(async () => ({ data: '760.004', error: null }));
    expect(await api.readRefundLimit({ tenantId: T, clientId: 'C1', returnValue: 1180 }, rpc)).toEqual({ limit: 760 });
    expect(rpc).toHaveBeenLastCalledWith('client_refund_limit', { p_tenant_id: T, p_client_id: 'C1', p_return_value: 1180 });
    await api.readRefundLimit({ tenantId: T, clientId: 'C1' }, rpc);
    expect(rpc).toHaveBeenLastCalledWith('client_refund_limit', { p_tenant_id: T, p_client_id: 'C1' });
    expect((await api.readRefundLimit({ tenantId: T, clientId: 'C1' }, async () => ({ data: null, error: null }))).error).toBeTruthy();
  });

  it('can_refund is asked once per user per session; an unknown answer is asked again', async () => {
    const rpc = vi.fn(async () => ({ data: true, error: null }));
    expect(await api.readCanRefund('u1', rpc)).toBe(true);
    expect(await api.readCanRefund('u1', rpc)).toBe(true);
    expect(rpc).toHaveBeenCalledTimes(1);
    const spy = vi.spyOn(console, 'error').mockImplementation(() => {});
    const bad = vi.fn(async () => ({ data: null, error: new Error('x') }));
    expect(await api.readCanRefund('u2', bad)).toBe(null);
    expect(await api.readCanRefund('u2', bad)).toBe(null);
    expect(bad).toHaveBeenCalledTimes(2);
    spy.mockRestore();
  });

  it('paid back per return: live refunds only', () => {
    const m = api.paidBackByReturn([
      { return_id: 'R1', amount: 300 }, { return_id: 'R1', amount: 200.5 },
      { return_id: 'R2', amount: 9, deleted_at: 'x' }, { return_id: null, amount: 5 },
    ]);
    expect(m.get('R1')).toBe(500.5);
    expect(m.has('R2')).toBe(false);
  });
});
