import { describe, it, expect, vi, beforeEach } from 'vitest';

/**
 * Saving the shop's Text style goes through set_shop_setting
 * (20261231_shop_preferences_permission), falls back to the direct save on a
 * server without it, and reports a refusal or a dropped connection truthfully.
 */
const calls = { rpc: [], upsert: [] };
let rpcResult;
let upsertResult;
let readRow;

vi.mock('./supabase', () => ({
  supabase: {
    rpc: vi.fn(async (name, args) => { calls.rpc.push([name, args]); return rpcResult; }),
    from: vi.fn(() => ({
      upsert: async (row, opts) => { calls.upsert.push([row, opts]); return upsertResult; },
      select: () => ({ eq: () => ({ eq: () => ({ maybeSingle: async () => readRow }) }) }),
    })),
  },
}));

const store = await import('./shopTextStyle');
const { classifyWriteFailure, isTransportFailure } = await import('./writeOutcome');

beforeEach(() => {
  calls.rpc = []; calls.upsert = [];
  rpcResult = { data: null, error: null };
  upsertResult = { error: null };
  readRow = { data: null, error: null };
  store.setShopTextStyleLocal('proper');
  vi.spyOn(console, 'error').mockImplementation(() => {});
});

describe('saveShopTextStyle', () => {
  it('saves through set_shop_setting with the exact parameters', async () => {
    rpcResult = { data: { ok: true, key: 'text_style', value: 'upper' }, error: null };
    const { error } = await store.saveShopTextStyle('T1', 'upper');
    expect(error).toBeNull();
    expect(calls.rpc).toEqual([['set_shop_setting', { p_tenant_id: 'T1', p_key: 'text_style', p_value: 'upper' }]]);
    expect(calls.upsert).toEqual([]);
    expect(store.getShopTextStyle()).toBe('upper');
  });

  it('falls back to the direct save when the server has no such function (PGRST202)', async () => {
    rpcResult = { data: null, error: { code: 'PGRST202', message: 'Could not find the function public.set_shop_setting(p_key, p_tenant_id, p_value) in the schema cache' } };
    const { error } = await store.saveShopTextStyle('T1', 'as_typed');
    expect(error).toBeNull();
    expect(calls.upsert).toEqual([[{ key: 'text_style', value: 'as_typed', tenant_id: 'T1' }, { onConflict: 'key,tenant_id' }]]);
    expect(store.getShopTextStyle()).toBe('as_typed');
  });

  it('a fallback refusal is reported, never swallowed', async () => {
    rpcResult = { data: null, error: { code: 'PGRST202', message: 'Could not find the function' } };
    upsertResult = { error: { code: '42501', message: 'new row violates row-level security policy for table "settings"' } };
    const { error } = await store.saveShopTextStyle('T1', 'upper');
    expect(error.message).toMatch(/row-level security/);
    expect(store.getShopTextStyle()).toBe('proper');
  });

  it('a refusal is shown in plain words, keeps its code, and does not fall back', async () => {
    rpcResult = { data: null, error: { code: '42501', message: 'SHOP_SETTING_FORBIDDEN: Only the shop owner can change this.' } };
    const { error } = await store.saveShopTextStyle('T1', 'upper');
    expect(error.message).toBe('Only the shop owner can change this.');
    expect(error.reason).toBe('SHOP_SETTING_FORBIDDEN');
    expect(calls.upsert).toEqual([]);
    expect(store.getShopTextStyle()).toBe('proper');
    const f = classifyWriteFailure(error);
    expect(f.maySaved).toBe(false);
    expect(f.detail).toBe('Only the shop owner can change this.');
  });

  it('a dropped connection is "could not confirm", never "not saved"', async () => {
    rpcResult = { data: null, error: { code: '', message: 'TypeError: Failed to fetch' } };
    const { error } = await store.saveShopTextStyle('T1', 'upper');
    expect(isTransportFailure(error)).toBe(true);
    expect(calls.upsert).toEqual([]);
    const f = classifyWriteFailure(error, { noun: 'change' });
    expect(f.kind).toBe('UNCONFIRMED');
    expect(f.title).not.toMatch(/not saved/i);
    expect(store.getShopTextStyle()).toBe('proper');
  });
});

describe('shopTextStyleSaved (Check again)', () => {
  it('true when the row holds what was sent, and applies it', async () => {
    readRow = { data: { value: 'upper' }, error: null };
    await expect(store.shopTextStyleSaved('T1', 'upper')).resolves.toBe(true);
    expect(store.getShopTextStyle()).toBe('upper');
  });
  it('false when it does not', async () => {
    readRow = { data: { value: 'proper' }, error: null };
    await expect(store.shopTextStyleSaved('T1', 'upper')).resolves.toBe(false);
  });
  it('throws when the read fails, so the screen keeps "could not confirm"', async () => {
    readRow = { data: null, error: new Error('Failed to fetch') };
    await expect(store.shopTextStyleSaved('T1', 'upper')).rejects.toThrow('Failed to fetch');
  });
});

describe('plainShopSettingError', () => {
  it('leaves other errors untouched', () => {
    const e = { message: 'TypeError: Failed to fetch' };
    expect(store.plainShopSettingError(e)).toBe(e);
  });
});
