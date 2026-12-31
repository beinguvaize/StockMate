// Barcode fill on the web: which codes, what the server's answers mean, and
// what may go into the form. Nothing reaches the network.
import { readFileSync } from 'fs';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';

let session;
vi.mock('./supabase', () => ({ supabase: { auth: { getSession: async () => ({ data: { session: await session } }) } } }));
const { applyTextStyle } = await import('./textCase');
const { lookupCode } = await import('./gtin');
const { lookupBarcode, lookupIsLive, barcodeTaken, shopCategory, fillFrom, undoPatch, LOOKUP_TIMEOUT_MS } = await import('./catalogLookup');

const GTIN = JSON.parse(readFileSync(new URL('../../shared/fixtures/gtin_cases.json', import.meta.url), 'utf8')).cases;
const ITEM = { display_name: 'Milma Ghee 200 ml', brand: 'Milma', pack_size: '200 ml', category_label: 'Dairy', source_label: 'Open Food Facts' };

describe('which barcodes are looked up', () => {
  it.each(GTIN)('$input: $why', ({ input, code }) => { expect(lookupCode(input)).toBe(code); });
  it('nothing at all', () => { expect(lookupCode(null)).toBe(null); expect(lookupCode(undefined)).toBe(null); });
});

describe('what the server says', () => {
  const store = new Map();
  let calls;
  const answer = (body, status = 200) => vi.stubGlobal('fetch', async (...a) => { calls.push(a); return new Response(JSON.stringify(body), { status }); });
  const memory = (m) => ({ getItem: (k) => m.get(k) ?? null, setItem: (k, v) => m.set(k, v), removeItem: (k) => m.delete(k) });
  const newSession = () => vi.stubGlobal('sessionStorage', memory(new Map()));
  beforeEach(() => {
    session = { access_token: 'jwt' }; calls = []; store.clear();
    vi.stubGlobal('localStorage', memory(store)); newSession();
    vi.spyOn(console, 'warn').mockImplementation(() => {});
  });
  afterEach(() => { vi.unstubAllGlobals(); vi.restoreAllMocks(); vi.useRealTimers(); });

  it('sends the barcode and the login, nothing about the shop', async () => {
    answer({ status: 'found', item: ITEM });
    expect(await lookupBarcode('8900000000012')).toEqual({ kind: 'found', item: ITEM });
    expect(calls[0][0]).toMatch(/\/functions\/v1\/catalog-lookup$/);
    expect(calls[0][1].body).toBe('{"barcode":"8900000000012"}');
    expect(calls[0][1].headers.Authorization).toBe('Bearer jwt');
    expect(lookupIsLive()).toBe(true);
  });
  it.each([['not_found', 'none'], ['try_later', 'fail'], ['limit', 'fail'], ['not_eligible', 'silent'], ['off', 'silent']])('%s -> %s', async (status, kind) => {
    answer({ status });
    expect(await lookupBarcode('8900000000012')).toEqual({ kind });
  });
  it('the function is not there (404): silent, also when it was there before', async () => {
    store.set('bl_catalog_lookup_live', '1');
    answer({ code: 'NOT_FOUND' }, 404);
    expect(await lookupBarcode('8900000000012')).toEqual({ kind: 'silent' });
    expect(lookupIsLive()).toBe(false);
  });
  it.each([
    ['HTTP 500', () => answer({ error: 'x' }, 500)],
    ['another shape', () => answer({ hello: 1 })],
    ['found without a name', () => answer({ status: 'found', item: {} })],
    ['signed out', () => { session = null; answer({}); }],
  ])('%s: silent until the function has answered once, then "could not"', async (_, make) => {
    make();
    expect(await lookupBarcode('8900000000012')).toEqual({ kind: 'silent' });
    store.set('bl_catalog_lookup_live', '1');
    expect(await lookupBarcode('8900000000012')).toEqual({ kind: 'fail' });
    expect(console.warn).toHaveBeenCalled();
  });
  it.each([
    ['a 404', () => answer({ code: 'NOT_FOUND' }, 404)],
    ['a 404 the browser hides', () => vi.stubGlobal('fetch', async (...a) => { calls.push(a); throw new TypeError('Failed to fetch'); })],
  ])('%s, never answered before: asked once a session, without a word in the console', async (_, make) => {
    make();
    for (let i = 0; i < 3; i += 1) expect(await lookupBarcode('8900000000012')).toEqual({ kind: 'silent' });
    expect(calls).toHaveLength(1);
    newSession();
    answer({ status: 'not_found' });
    expect(await lookupBarcode('8900000000012')).toEqual({ kind: 'none' });
    expect(await lookupBarcode('8900000000012')).toEqual({ kind: 'none' });
    expect(calls).toHaveLength(3);
    expect(console.warn).not.toHaveBeenCalled();
  });
  it('a lost connection once it has answered: "could not", and asked again', async () => {
    store.set('bl_catalog_lookup_live', '1');
    vi.stubGlobal('fetch', async (...a) => { calls.push(a); throw new TypeError('Failed to fetch'); });
    for (let i = 0; i < 2; i += 1) expect(await lookupBarcode('8900000000012')).toEqual({ kind: 'fail' });
    expect(calls).toHaveLength(2);
    expect(console.warn).toHaveBeenCalled();
  });
  it('reading the login hangs: the same 10 seconds, and nothing is sent when it comes back', async () => {
    vi.useFakeTimers();
    store.set('bl_catalog_lookup_live', '1');
    let back;
    session = new Promise((ok) => { back = ok; });
    answer({ status: 'not_found' });
    const p = lookupBarcode('8900000000012');
    await vi.advanceTimersByTimeAsync(LOOKUP_TIMEOUT_MS);
    expect(await p).toEqual({ kind: 'fail' });
    back({ access_token: 'jwt' });
    await vi.advanceTimersByTimeAsync(10);
    expect(calls).toEqual([]);
  });
  it('gives up after 10 seconds', async () => {
    vi.useFakeTimers();
    store.set('bl_catalog_lookup_live', '1');
    vi.stubGlobal('fetch', (_, { signal }) => new Promise((_ok, no) => { signal.addEventListener('abort', () => no(new Error('aborted'))); }));
    const p = lookupBarcode('8900000000012');
    await vi.advanceTimersByTimeAsync(LOOKUP_TIMEOUT_MS);
    expect(await p).toEqual({ kind: 'fail' });
  });
});

describe('what goes into the form', () => {
  const own = ['Grocery', 'Oils', 'dairy', 'Bakeries', 'Glass'];
  it('the shop\'s own category, in its own spelling', () => {
    expect(shopCategory('Dairy', own)).toBe('dairy');
    expect(shopCategory('Oil', own)).toBe('Oils');
    expect(shopCategory('Bakery', own)).toBe('Bakeries');
    expect(shopCategory('Tea & Coffee', ['Tea', 'Tea and Coffee', 'Tea-Coffee'])).toBe('Tea-Coffee');
    expect(shopCategory('Snacks', own)).toBe(null);
    expect(shopCategory(null, own)).toBe(null);
  });
  it('empty fields only', () => {
    expect(fillFrom(ITEM, { name: ' ', category: '' }, { categories: own })).toMatchObject({ patch: { name: 'Milma Ghee 200 ml', category: 'dairy' }, category: 'dairy', kind: 'found' });
    expect(fillFrom(ITEM, { name: 'Milma Nei 200', category: 'Mine' }, { categories: own })).toMatchObject({ patch: {}, filled: {}, kind: 'found' });
    expect(fillFrom(ITEM, { name: '', category: '' })).toMatchObject({ patch: { name: 'Milma Ghee 200 ml' }, category: 'Dairy', kind: 'found' });
    expect(fillFrom({ ...ITEM, category_label: null }, { name: '', category: '' })).toMatchObject({ category: null, kind: 'part' });
  });
  it('in the shop\'s text style; its own category as it wrote it', () => {
    const style = (s) => applyTextStyle(s, 'upper');
    expect(fillFrom(ITEM, {}, { style })).toMatchObject({ patch: { name: 'MILMA GHEE 200 ML' }, category: 'DAIRY' });
    expect(fillFrom(ITEM, {}, { style, categories: own }).patch.category).toBe('dairy');
  });
  it('never anything but name and category', () => {
    const { patch } = fillFrom({ ...ITEM, price: 5, hsn: '1', image_source_url: 'x' }, {}, { categories: own });
    expect(Object.keys(patch)).toEqual(['name', 'category']);
  });
  it('undo leaves what he changed since', () => {
    const { filled } = fillFrom(ITEM, {}, { categories: own });
    expect(undoPatch(filled, { name: 'Milma Ghee 200 ml', category: 'dairy' })).toEqual({ name: '', category: '' });
    expect(undoPatch(filled, { name: 'Ghee jar', category: 'dairy' })).toEqual({ category: '' });
  });
  it('a barcode already on a product, with or without the leading 0', () => {
    const have = new Set(['012345678905', '0600000000019', 'SHELF-1']);
    for (const c of ['012345678905', '0012345678905', ' 012345678905 ', '600000000019', 'SHELF-1']) expect(barcodeTaken(c, have), c).toBe(true);
    for (const c of ['', '8900000000012', '12345678905']) expect(barcodeTaken(c, have), c).toBe(false);
    expect(barcodeTaken('1', undefined)).toBe(false);
  });
});
