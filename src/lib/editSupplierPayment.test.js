import { describe, it, expect, vi } from 'vitest';
import { editSupplierPaymentKeepingDetails } from './editSupplierPayment';

const T = 'tenant-1';

function fakeClient({ row = { id: 'SUPP-1', reference_no: 'UTR 4471', note: 'Paid by Ravi' }, readError = null, rpcError = null } = {}) {
  const reads = [];
  const rpc = vi.fn(async () => (rpcError ? { data: null, error: rpcError } : { data: 'SUPP-NEW', error: null }));
  const from = (table) => {
    const calls = [];
    const b = {};
    for (const m of ['select', 'eq', 'is']) b[m] = (...a) => { calls.push([m, ...a]); return b; };
    b.maybeSingle = async () => { reads.push({ table, calls }); return { data: readError ? null : row, error: readError }; };
    return b;
  };
  return { client: { from, rpc }, rpc, reads };
}

describe('editing a supplier payment keeps its reference and note', () => {
  it('an amount-only edit sends the payment\'s existing reference and note', async () => {
    const { client, rpc, reads } = fakeClient();
    const res = await editSupplierPaymentKeepingDetails(client, T, 'SUPP-1', { amount: 750 });
    expect(res).toEqual({ success: true, newId: 'SUPP-NEW' });
    expect(rpc).toHaveBeenCalledWith('edit_supplier_payment', {
      p_tenant_id: T, p_payment_id: 'SUPP-1', p_amount: 750,
      p_method: null, p_date: null, p_reference_no: 'UTR 4471', p_note: 'Paid by Ravi',
    });
    expect(reads[0].table).toBe('supplier_payments');
    expect(reads[0].calls).toContainEqual(['eq', 'tenant_id', T]);
    expect(reads[0].calls).toContainEqual(['eq', 'id', 'SUPP-1']);
    expect(reads[0].calls).toContainEqual(['is', 'deleted_at', null]);
  });

  it('a payment with no reference or note sends null for them', async () => {
    const { client, rpc } = fakeClient({ row: { id: 'SUPP-1', reference_no: null, note: null } });
    await editSupplierPaymentKeepingDetails(client, T, 'SUPP-1', { amount: 10 });
    expect(rpc.mock.calls[0][1]).toMatchObject({ p_reference_no: null, p_note: null });
  });

  it('values the caller passes are sent as given, with no read', async () => {
    const { client, rpc, reads } = fakeClient();
    await editSupplierPaymentKeepingDetails(client, T, 'SUPP-1', { amount: 10, reference_no: 'NEW', note: null });
    expect(reads).toHaveLength(0);
    expect(rpc.mock.calls[0][1]).toMatchObject({ p_reference_no: 'NEW', p_note: null });
  });

  it('cannot read the payment: refuses, does not save it with them blanked', async () => {
    const boom = { message: 'network' };
    const { client, rpc } = fakeClient({ readError: boom });
    const res = await editSupplierPaymentKeepingDetails(client, T, 'SUPP-1', { amount: 10 });
    expect(res).toEqual({ success: false, error: boom });
    expect(rpc).not.toHaveBeenCalled();
  });

  it('payment gone: refuses with a plain reason', async () => {
    const { client, rpc } = fakeClient({ row: null });
    const res = await editSupplierPaymentKeepingDetails(client, T, 'SUPP-1', { amount: 10 });
    expect(res.success).toBe(false);
    expect(res.error.message).toMatch(/not found, or already deleted/);
    expect(rpc).not.toHaveBeenCalled();
  });

  it('the server\'s error comes back as it is', async () => {
    const boom = { message: 'Amount must be positive' };
    const { client } = fakeClient({ rpcError: boom });
    const res = await editSupplierPaymentKeepingDetails(client, T, 'SUPP-1', { amount: 10 });
    expect(res).toEqual({ success: false, error: boom });
  });
});
