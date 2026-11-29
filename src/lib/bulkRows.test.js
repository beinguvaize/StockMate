import { describe, it, expect } from 'vitest';
import { maskGstin, plainLabel, rowErrors, rowOutcome, summarize, needsLook, isLocked, isMissingRpc, rpcRowStatuses, recheckStatuses, singleAddSplit } from './bulkRows';
import { defaultMapping, applyMapping, mappingProblems } from './importMapping';
import { isTransportFailure } from './writeOutcome';

describe('bulk add rows', () => {
  it('part-hides a GSTIN for the screen only', () => {
    expect(maskGstin('29ABCDE1234F1Z5')).toBe('29••••••••••1Z5');
    expect(maskGstin('')).toBe('');
    expect(maskGstin('29AB')).toBe('29AB');
  });

  it('writes column names in sentence case, without the star', () => {
    expect(plainLabel('Cost price*')).toBe('Cost price');
    expect(plainLabel('Selling Price*')).toBe('Selling price');
    expect(plainLabel('GST %')).toBe('GST %');
  });

  it('keeps the same checks, in plain words', () => {
    const cols = [
      { key: 'name', label: 'Product name*', required: true },
      { key: 'costPrice', label: 'Cost price*', num: true, required: true, validate: (v) => Number(v) > 0 || 'Cost price must be more than 0' },
      { key: 'stock', label: 'Opening stock', num: true },
    ];
    expect(rowErrors({ name: '', costPrice: '0', stock: 'twenty' }, cols)).toEqual({
      name: 'Product name is required',
      costPrice: 'Cost price must be more than 0',
      stock: 'Opening stock must be a number',
    });
    expect(rowErrors({ name: 'Item', costPrice: '5', stock: '' }, cols)).toEqual({});
  });

  it('tells a refusal from a lost answer', () => {
    const opts = { isTransport: isTransportFailure };
    expect(rowOutcome(null, opts)).toEqual({ state: 'saved' });
    expect(rowOutcome({ message: 'duplicate key value violates unique constraint "products_barcode_key"' }, opts).state).toBe('failed');
    expect(rowOutcome(new TypeError('Failed to fetch'), opts).state).toBe('unsure');
    // The chunk's answer was lost and the row's own id is already there.
    expect(rowOutcome({ code: '23505', message: 'duplicate key value violates unique constraint "products_pkey"' }, { ...opts, firstTryDropped: true }).state).toBe('unsure');
    expect(rowOutcome({ code: '23505', message: 'duplicate key value violates unique constraint "products_pkey"' }, opts).state).toBe('failed');
    expect(rowOutcome({ message: '' }, opts).reason).toBe('The shop refused it and gave no reason.');
  });

  it('counts the summary tiles from row statuses', () => {
    const st = [
      { state: 'saved' }, { state: 'saved', note: 'HSN left blank' }, { state: 'failed', reason: 'x' },
      { state: 'unsure', reason: 'y' }, { state: 'skipped' }, undefined,
    ];
    expect(summarize(st)).toEqual({ sent: 4, saved: 2, noted: 1, failed: 1, unsure: 1 });
    expect(st.filter(needsLook)).toHaveLength(3);
  });
});

describe('bulk add through bulk_add_products', () => {
  const sent = [{ r: 0, id: 'PROD-a' }, { r: 3, id: 'PROD-b' }, { r: 5, id: 'PROD-c' }];

  it('matches the answer to rows by id, with the real reason on each', () => {
    const data = { ok: false, rows: [
      { id: 'PROD-c', status: 'held', reason: 'Not saved yet: fix or clear the refused rows, then add again.' },
      { id: 'PROD-a', status: 'refused', reason: 'A product called "Tea" is already in the shop.' },
      { id: 'PROD-b', status: 'refused', reason: 'Barcode 123 is already on another product.' },
    ] };
    const st = rpcRowStatuses(data, sent);
    expect(st[0]).toEqual({ state: 'failed', reason: 'A product called "Tea" is already in the shop.' });
    expect(st[3].reason).toMatch(/Barcode 123/);
    expect(st[5].state).toBe('held');
    expect(summarize(Object.values(st))).toMatchObject({ sent: 3, saved: 0, failed: 3 });
    expect(Object.values(st).every(needsLook)).toBe(true);
  });

  it('keeps the HSN note on a saved row and flags a row the answer left out', () => {
    const st = rpcRowStatuses({ ok: true, rows: [{ id: 'PROD-a', status: 'saved' }, { id: 'PROD-b', status: 'saved' }] }, sent, { 3: 'HSN 12 left blank' });
    expect(st[0]).toEqual({ state: 'saved', note: undefined });
    expect(st[3]).toEqual({ state: 'saved', note: 'HSN 12 left blank' });
    expect(st[5].state).toBe('unsure');
  });

  it('locks saved and maybe-saved rows only', () => {
    expect(isLocked({ state: 'saved' })).toBe(true);
    expect(isLocked({ state: 'unsure' })).toBe(true);
    expect(isLocked({ state: 'failed' })).toBe(false);
    expect(isLocked({ state: 'held' })).toBe(false);
    expect(isLocked(undefined)).toBe(false);
  });

  it('falls back only when the function is not on the database', () => {
    expect(isMissingRpc({ code: 'PGRST202', message: 'Could not find the function public.bulk_add_products' })).toBe(true);
    expect(isMissingRpc({ message: 'Could not find the function public.bulk_add_products(p_rows, ...) in the schema cache' })).toBe(true);
    expect(isMissingRpc({ code: 'P0001', message: 'Access denied' })).toBe(false);
    expect(isMissingRpc(new TypeError('Failed to fetch'))).toBe(false);
    expect(isMissingRpc(null)).toBe(false);
  });

  it('re-check marks found rows saved and frees the rest', () => {
    const st = recheckStatuses(sent, new Set(['PROD-b']));
    expect(st).toEqual({ 0: null, 3: { state: 'saved', note: undefined }, 5: null });
  });
});

describe('import column matching', () => {
  const cols = [
    { key: 'name', label: 'Name', required: true },
    { key: 'sellingPrice', label: 'Selling Price', required: true },
    { key: 'hsn', label: 'HSN Code' },
  ];
  const headers = ['Item Name', 'Sale Price', 'HSN/SAC', 'MRP'];
  // What resolveHeaders gives for these headers: hsn_code is a field the
  // importer never read, so it must start as "Do not import".
  const headerToKey = { 'Item Name': 'name', 'Sale Price': 'sellingPrice', 'HSN/SAC': 'hsn_code' };

  it('starts from the automatic matches, limited to fields the importer reads', () => {
    expect(defaultMapping(headers, headerToKey, cols)).toEqual({ 'Item Name': 'name', 'Sale Price': 'sellingPrice', 'HSN/SAC': '', MRP: '' });
  });

  it('reads only mapped columns, exactly as the importer did', () => {
    const m = defaultMapping(headers, headerToKey, cols);
    expect(applyMapping([{ 'Item Name': 'Item', 'Sale Price': 10, 'HSN/SAC': '1006', MRP: 12 }], m)).toEqual([{ name: 'Item', sellingPrice: 10 }]);
    expect(applyMapping([{ 'HSN/SAC': '1006' }], { ...m, 'HSN/SAC': 'hsn' })).toEqual([{ hsn: '1006' }]);
  });

  it('names required fields left without a column', () => {
    expect(mappingProblems({ 'Item Name': 'name', 'Sale Price': '' }, cols)).toEqual(['Selling Price']);
    expect(mappingProblems({ 'Item Name': 'name', 'Sale Price': 'sellingPrice' }, cols)).toEqual([]);
  });
});

describe('singleAddSplit (the single Add item form through bulk_add_products)', () => {
  const row = {
    id: 'PROD-1', tenant_id: 't1', name: ' Rice 5kg ', category: 'Grocery', sellingPrice: 320, costPrice: 280,
    stock: 12, taxRate: 5, unit: 'bag', hsn_code: '1006', barcode: '890', lowStockThreshold: 10,
    product_type: 'STANDARD', wholesale_price: 300,
  };
  it('sends the opening figures to the function and every other column to the update', () => {
    const s = singleAddSplit(row);
    expect(s.rpcRow).toEqual({ id: 'PROD-1', name: 'Rice 5kg', category: 'Grocery', sellingPrice: 320, costPrice: 280, stock: 12, taxRate: 5, unit: 'bag', hsn_code: '1006', barcode: '890' });
    expect(s.rest).toMatchObject({ name: ' Rice 5kg ', lowStockThreshold: 10, product_type: 'STANDARD', wholesale_price: 300 });
    for (const k of ['id', 'tenant_id', 'stock', 'costPrice']) expect(s.rest).not.toHaveProperty(k);
  });
  it('leaves rows the function would refuse to the old insert', () => {
    expect(singleAddSplit({ ...row, costPrice: 0, stock: 0 })).toBeNull();      // a service
    expect(singleAddSplit({ ...row, sellingPrice: 0 })).toBeNull();             // a RAW item
    expect(singleAddSplit({ ...row, name: '  ' })).toBeNull();
    expect(singleAddSplit({ ...row, stock: -1 })).toBeNull();
    expect(singleAddSplit({ ...row, taxRate: 101 })).toBeNull();
    expect(singleAddSplit({ ...row, id: undefined })).toBeNull();
  });
  it('no opening stock still goes through the function (it writes the balance row)', () => {
    expect(singleAddSplit({ ...row, stock: 0 }).rpcRow.stock).toBe(0);
  });
});
