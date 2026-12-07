import { describe, it, expect, vi } from 'vitest';
import { updateProductRow, rereadProducts } from './productUpdate';

const deps = (over = {}) => ({
  tenantId: 'T1',
  isElectron: () => false,
  restUpdate: vi.fn(async () => ({ error: null })),
  isOfflineError: (e) => /failed to fetch/i.test(String(e?.message || e)),
  queueFirst: vi.fn(async () => ({ queued: true, opIds: ['op1'], stop: null })),
  queueAfterTransportFailure: vi.fn(async () => true),
  upsertCachedRow: vi.fn(async () => {}),
  applyLocal: vi.fn(),
  refetch: vi.fn(async () => {}),
  ...over,
});

describe('product update path', () => {
  it('default callers still re-read after every save, and the patch loses server columns', async () => {
    const d = deps();
    expect(await updateProductRow(d, 'p1', { taxRate: 18, id: 'x', tenant_id: 'y', updated_at: 'z' })).toEqual({ error: null });
    expect(d.restUpdate).toHaveBeenCalledWith('products', { taxRate: 18 }, { id: 'p1', tenant_id: 'T1' });
    expect(d.refetch).toHaveBeenCalledTimes(1);
    await updateProductRow(d, 'p2', { sellingPrice: 5 }, {});
    expect(d.refetch).toHaveBeenCalledTimes(2);
  });

  it('{ refresh: false } skips the re-read and nothing else', async () => {
    const d = deps();
    expect(await updateProductRow(d, 'p1', { taxRate: 5 }, { refresh: false })).toEqual({ error: null });
    expect(d.restUpdate).toHaveBeenCalledTimes(1);
    expect(d.refetch).not.toHaveBeenCalled();
  });

  it('a refusal comes back with its error and no re-read, either way', async () => {
    const err = { message: 'permission denied for table products' };
    for (const opts of [undefined, { refresh: false }]) {
      const d = deps({ restUpdate: vi.fn(async () => ({ error: err })) });
      expect(await updateProductRow(d, 'p1', { taxRate: 5 }, opts)).toEqual({ error: err });
      expect(d.refetch).not.toHaveBeenCalled();
    }
  });

  it('desktop: queued, cached and applied locally, no network, no re-read (unchanged)', async () => {
    for (const opts of [undefined, { refresh: false }]) {
      const d = deps({ isElectron: () => true });
      expect(await updateProductRow(d, 'p1', { taxRate: 12 }, opts)).toEqual({ error: null, queued: true });
      expect(d.restUpdate).not.toHaveBeenCalled();
      expect(d.queueFirst).toHaveBeenCalledWith({ table: 'products', type: 'update', payload: { taxRate: 12, id: 'p1', tenant_id: 'T1' } }, 'updateProduct');
      expect(d.upsertCachedRow).toHaveBeenCalledWith('products', { taxRate: 12, id: 'p1', tenant_id: 'T1' });
      expect(d.applyLocal).toHaveBeenCalledWith('p1', { taxRate: 12 });
      expect(d.refetch).not.toHaveBeenCalled();
    }
  });

  it('web, connection dropped: the old queued answer, unchanged', async () => {
    const d = deps({ restUpdate: vi.fn(async () => ({ error: new TypeError('Failed to fetch') })) });
    expect(await updateProductRow(d, 'p1', { taxRate: 12 })).toEqual({ error: null, queued: true });
    expect(d.queueAfterTransportFailure).toHaveBeenCalledTimes(1);
    expect(d.refetch).not.toHaveBeenCalled();
  });
});

describe('product update when the local write fails', () => {
  it('desktop, offline: "Not saved", nothing cached or applied', async () => {
    const stop = { success: false, error: { code: 'LOCAL_WRITE_FAILED', message: 'Not saved.' }, data: null };
    const d = deps({ isElectron: () => true, queueFirst: vi.fn(async () => ({ queued: false, stop })) });
    expect(await updateProductRow(d, 'p1', { taxRate: 12 })).toBe(stop);
    expect(d.restUpdate).not.toHaveBeenCalled();
    expect(d.upsertCachedRow).not.toHaveBeenCalled();
    expect(d.applyLocal).not.toHaveBeenCalled();
  });

  it('desktop, online: sent to the server instead, and the server result is what comes back', async () => {
    const d = deps({ isElectron: () => true, queueFirst: vi.fn(async () => ({ queued: false, stop: null })) });
    expect(await updateProductRow(d, 'p1', { taxRate: 12 })).toEqual({ error: null });
    expect(d.restUpdate).toHaveBeenCalledTimes(1);
    expect(d.applyLocal).not.toHaveBeenCalled();
  });

  it('web, connection dropped and nothing could be queued: the transport error, never "queued"', async () => {
    const err = new TypeError('Failed to fetch');
    const d = deps({ restUpdate: vi.fn(async () => ({ error: err })), queueAfterTransportFailure: vi.fn(async () => false) });
    expect(await updateProductRow(d, 'p1', { taxRate: 12 })).toEqual({ error: err });
    expect(d.applyLocal).not.toHaveBeenCalled();
  });
});

describe('re-read of the product list', () => {
  it('sets the rows when the read works', async () => {
    const setRows = vi.fn();
    expect(await rereadProducts({ readAll: async () => ({ data: [{ id: 'a' }], error: null, complete: true }), setRows })).toEqual({ error: null });
    expect(setRows).toHaveBeenCalledWith([{ id: 'a' }]);
  });
  it('a failed or thrown read leaves the list alone and hands back the reason', async () => {
    const setRows = vi.fn();
    const err = { message: 'canceling statement due to statement timeout' };
    expect(await rereadProducts({ readAll: async () => ({ data: [], error: err, complete: false }), setRows })).toEqual({ error: err });
    const thrown = new TypeError('Failed to fetch');
    expect(await rereadProducts({ readAll: async () => { throw thrown; }, setRows })).toEqual({ error: thrown });
    expect(setRows).not.toHaveBeenCalled();
  });
});
