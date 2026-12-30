// catalog-lookup (edge function): the barcode rule, the name, the category and
// the handler, against a pretend Open Food Facts. Nothing reaches the network.
import { readFileSync } from 'fs';
import { describe, it, expect } from 'vitest';
import { lookupCode } from '../../supabase/functions/catalog-lookup/gtin.ts';
import { clean, displayName, tidySize, NAME_MAX } from '../../supabase/functions/catalog-lookup/naming.ts';
import { categoryKey, CATEGORY_LABELS } from '../../supabase/functions/catalog-lookup/categories.ts';
import { userAgent } from '../../supabase/functions/catalog-lookup/off.ts';
import { handle } from '../../supabase/functions/catalog-lookup/handler.ts';
import { applyTextStyle } from './textCase';

const GTIN = JSON.parse(readFileSync(new URL('../../shared/fixtures/gtin_cases.json', import.meta.url), 'utf8')).cases;
const CODE = '8900000000012';
const FOOD = 'world.openfoodfacts.org';
const BEAUTY = 'world.openbeautyfacts.org';
const PRODUCTS = 'world.openproductsfacts.org';

describe('which barcodes are looked up', () => {
  it.each(GTIN)('$input: $why', ({ input, code }) => { expect(lookupCode(input)).toBe(code); });
  it('anything but text is refused', () => { for (const v of [null, undefined, 8900000000012, {}]) expect(lookupCode(v)).toBe(null); });
});

describe('the name', () => {
  it.each([
    ['brand, name and size', { name: 'Ghee', brand: 'Milma', pack_size: '200 ml' }, 'Milma Ghee 200 ml'],
    ['brand already in the name', { name: 'Milma Ghee', brand: 'MILMA', pack_size: '200ML' }, 'Milma Ghee 200 ml'],
    ['brand written another way', { name: 'Parle G Biscuit', brand: 'Parle-G', pack_size: '80 g' }, 'Parle G Biscuit 80 g'],
    ['the name opens with the brand\'s first word', { name: 'Britannia Marie', brand: 'Britannia Industries' }, 'Britannia Marie'],
    ['letters inside another word are not the brand', { name: 'Kitchen Salt', brand: 'ITC' }, 'ITC Kitchen Salt'],
    ['size already in the name', { name: 'Milma Ghee 200ml', brand: 'Milma', pack_size: '200 ml' }, 'Milma Ghee 200ml'],
    ['the same amount in another unit', { name: 'Salt 1 kg', pack_size: '1000 g' }, 'Salt 1 kg'],
    ['a longer number is not the size', { name: 'Water 1200 ml pack', pack_size: '200 ml' }, 'Water 1200 ml pack 200 ml'],
    ['a multipack keeps its count', { name: 'Biscuit 50 g', pack_size: '6 x 50 g' }, 'Biscuit 50 g 6 x 50 g'],
    ['no brand, no size', { name: 'Ghee', brand: null, pack_size: null }, 'Ghee'],
    ['Malayalam', { name: 'മിൽമ നെയ്യ്', brand: 'മിൽമ', pack_size: '200 ml' }, 'മിൽമ നെയ്യ് 200 ml'],
  ])('%s', (_, item, want) => { expect(displayName(item)).toBe(want); });

  it('ALL CAPS goes into the shop\'s own style, with the unit left small', () => {
    const name = displayName({ name: 'MILMA GHEE', brand: 'MILMA', pack_size: '200 ML' });
    expect(applyTextStyle(name, 'proper')).toBe('Milma Ghee 200 ml');
    expect(applyTextStyle(name, 'upper')).toBe('MILMA GHEE 200 ML');
    expect(displayName({ name: "HALDIRAM'S DAL 5KG", brand: 'MTR' })).toBe("MTR Haldiram's Dal 5KG");
    expect(displayName({ name: 'iPhone Cover', brand: 'ACME' })).toBe('Acme iPhone Cover');
  });
  it('HTML and control characters go; Malayalam joiners stay', () => {
    expect(clean('<b>Dal</b>&nbsp;&amp; Rice\u0000\n\u202Etest &lt;script&gt;x')).toBe('Dal & Rice test x');
    expect(clean('ന\u200Dന')).toBe('ന\u200Dന');
    expect(tidySize('200ML ℮')).toBe('200 ml');
  });
  it('too long: the name is cut at a word, the size stays', () => {
    const out = displayName({ name: 'word '.repeat(60), pack_size: '200 ml' });
    expect(out.length).toBeLessThanOrEqual(NAME_MAX);
    expect(out).toMatch(/word 200 ml$/);
  });
});

describe('the category', () => {
  it.each([
    [['en:fats', 'en:animal-fats', 'en:butter-fat', 'en:ghee'], 'dairy'],
    [['en:plant-based-foods', 'en:vegetable-fats', 'en:vegetable-oils'], 'oil'],
    [['en:beverages', 'en:hot-beverages', 'en:teas'], 'tea'],
    [['en:snacks', 'en:sweet-snacks', 'en:biscuits-and-cakes', 'en:biscuits'], 'snacks'],
    [['en:snacks', 'en:sweet-snacks', 'en:biscuits-and-cakes', 'en:cakes'], 'bakery'],
    [['en:breads', 'en:rusks'], 'bakery'],
    [['en:body', 'en:hygiene', 'en:soaps'], 'soap'],
    [['en:hair', 'en:shampoos'], 'care'],
    [['en:sauces', 'en:condiments'], null],
    [['en:fruits', 'en:jams'], null],
    [['fr:quelque-chose'], null],
    [[], null], [undefined, null], ['en:teas', null],
  ])('%j -> %s', (tags, want) => { expect(categoryKey(tags)).toBe(want); });
  it('16 keys, each with a label', () => { expect(Object.keys(CATEGORY_LABELS)).toHaveLength(16); });
});

// ── a pretend Open Food Facts and a pretend database ────────────────────────
const reply = (body, status = 200, headers = {}) => new Response(typeof body === 'string' ? body : JSON.stringify(body), { status, headers });
const UNKNOWN = () => reply({ code: CODE, status: 'failure', result: { id: 'product_not_found' }, errors: [] }, 404);
const KNOWN = (over = {}) => () => reply({
  code: CODE, status: 'success', result: { id: 'product_found' },
  product: { product_name: 'Desi Ghee', product_name_en: 'Ghee', brands: 'Milma, Other', quantity: '200ml', categories_tags: ['en:fats', 'en:ghee'], image_front_url: 'https://images.example.test/1.jpg', last_modified_t: 1700000000, ...over },
});
const SLOW = (_, { signal }) => new Promise((_ok, no) => { signal.addEventListener('abort', () => no(new DOMException('aborted', 'AbortError'))); });

function setup({ sites = {}, begin = { status: 'fetch', item: null }, ...over } = {}) {
  const seen = { asked: [], begun: [], finished: [], log: [], errors: [] };
  const deps = {
    contact: 'contact-goes-here', on: undefined, siteMs: 30, totalMs: 70,
    signedIn: async (jwt) => jwt === 'good',
    shopOf: async () => ({ data: 'shop-1', error: null }),
    begin: async (...a) => { seen.begun.push(a); return { data: begin, error: null }; },
    finish: async (...a) => { seen.finished.push(a); return { data: 'kept', error: null }; },
    fetch: async (url, init) => {
      seen.asked.push({ host: new URL(url).host, url, init });
      return (sites[new URL(url).host] ?? UNKNOWN)(url, init);
    },
    log: (...a) => seen.log.push(a), logError: (...a) => seen.errors.push(a), ...over,
  };
  const ask = async (barcode = CODE, jwt = 'good') => {
    const res = await handle(new Request('https://x.test/catalog-lookup', {
      method: 'POST', headers: jwt ? { Authorization: `Bearer ${jwt}` } : {}, body: JSON.stringify({ barcode }),
    }), deps);
    return { http: res.status, ...(await res.json()) };
  };
  return { ask, seen };
}
const hosts = (seen) => seen.asked.map((a) => a.host);

describe('asking the three sites', () => {
  it('found on Food: the item, and the other two are not asked', async () => {
    const { ask, seen } = setup({ sites: { [FOOD]: KNOWN() } });
    expect(await ask()).toEqual({
      http: 200, status: 'found', code: CODE, item: {
        display_name: 'Milma Ghee 200 ml', name: 'Ghee', brand: 'Milma', pack_size: '200 ml', category_key: 'dairy', category_label: 'Dairy',
        source_label: 'Open Food Facts', source_url: `https://${FOOD}/product/${CODE}`,
      },
    });
    expect(hosts(seen)).toEqual([FOOD]);
    expect(seen.asked[0].url).toMatch(`https://${FOOD}/api/v3.6/product/${CODE}?fields=`);
    expect(seen.asked[0].init.headers['User-Agent']).toBe('bookledger/1.0 (contact-goes-here)');
    expect(seen.finished).toEqual([[CODE, 'FOUND', expect.objectContaining({ source: 'OFF_FOOD', name: 'Ghee', licence: 'ODbL', source_modified_at: '2023-11-14T22:13:20.000Z', source_categories: ['en:fats', 'en:ghee'] }), null]]);
    expect(JSON.stringify(seen.log)).not.toContain('shop-1');
  });
  it.each([[BEAUTY, 'OFF_BEAUTY', 'Open Beauty Facts', 2], [PRODUCTS, 'OFF_PRODUCTS', 'Open Products Facts', 3]])('found on %s', async (host, source, label, calls) => {
    const { ask, seen } = setup({ sites: { [host]: KNOWN() } });
    expect((await ask()).item.source_label).toBe(label);
    expect(seen.asked).toHaveLength(calls);
    expect(seen.finished[0][2].source).toBe(source);
  });
  it('unknown to all three: MISS is kept', async () => {
    const { ask, seen } = setup();
    expect(await ask()).toEqual({ http: 200, status: 'not_found', code: CODE });
    expect(hosts(seen)).toEqual([FOOD, BEAUTY, PRODUCTS]);
    expect(seen.finished).toEqual([[CODE, 'MISS', null, null]]);
  });
  it('a product with no name is no answer', async () => {
    const { ask, seen } = setup({ sites: { [FOOD]: KNOWN({ product_name: ' ', product_name_en: '123' }) } });
    expect((await ask()).status).toBe('not_found');
    expect(seen.asked).toHaveLength(3);
  });
  it('no English name: the one there is; brands as a list', async () => {
    const { ask } = setup({ sites: { [FOOD]: KNOWN({ product_name_en: undefined, brands: ['Milma'] }) } });
    expect((await ask()).item.display_name).toBe('Milma Desi Ghee 200 ml');
  });

  it.each([
    ['HTTP 500', () => reply('oops', 500)],
    ['not JSON', () => reply('<html>')],
    ['a 404 that is not theirs', () => reply('<html>gone</html>', 404)],
    ['JSON of another shape', () => reply({ hello: 1 })],
    ['too big', () => reply('x'.repeat(200_001))],
    ['no connection', () => { throw new TypeError('network'); }],
    ['slow', SLOW],
    ['sent to another host', () => reply('', 302, { Location: 'https://evil.example.test/api/v3/product/1' })],
    ['sent to a plain http address', () => reply('', 302, { Location: `http://${BEAUTY}/api/v3/product/1` })],
  ])('one site fails (%s): the others are asked, and MISS is never kept', async (_, bad) => {
    const { ask, seen } = setup({ sites: { [FOOD]: bad } });
    expect(await ask()).toEqual({ http: 200, status: 'try_later', code: CODE });
    expect(hosts(seen)).toEqual([FOOD, BEAUTY, PRODUCTS]);
    expect(seen.finished[0].slice(0, 3)).toEqual([CODE, 'ERROR', null]);
    expect(seen.finished[0][3]).toMatch(/^OFF_FOOD: /);
  });
  it('one site fails, the next knows it: found', async () => {
    const { ask } = setup({ sites: { [FOOD]: SLOW, [BEAUTY]: KNOWN() } });
    expect((await ask()).status).toBe('found');
  });
  it.each([429, 503])('over their limit (%i): nobody else is asked', async (status) => {
    const { ask, seen } = setup({ sites: { [FOOD]: () => reply('', status) } });
    expect((await ask()).status).toBe('try_later');
    expect(seen.asked).toHaveLength(1);
    expect(seen.finished[0]).toEqual([CODE, 'ERROR', null, `OFF_FOOD: bad_status_${status}`]);
  });
  it('all slow: stops at the total time, never MISS', async () => {
    const { ask, seen } = setup({ sites: { [FOOD]: SLOW, [BEAUTY]: SLOW, [PRODUCTS]: SLOW }, siteMs: 40, totalMs: 60 });
    expect((await ask()).status).toBe('try_later');
    expect(seen.asked).toHaveLength(2);
    expect(seen.finished[0][1]).toBe('ERROR');
  });
  it('sent to a sister site: followed, and the source is the site that answered', async () => {
    const { ask, seen } = setup({ sites: { [FOOD]: () => reply('', 302, { Location: `https://${BEAUTY}/api/v3.6/product/${CODE}` }), [BEAUTY]: KNOWN() } });
    expect((await ask()).item.source_label).toBe('Open Beauty Facts');
    expect(seen.asked).toHaveLength(2);
    expect(seen.asked.every((a) => a.init.redirect === 'manual')).toBe(true);
  });
  it('the contact is always one plain header value', () => {
    expect(userAgent('a\r\nX-Evil: 1 (b)')).toBe('bookledger/1.0 (aX-Evil: 1 b)');
  });
});

describe('what is kept can be kept', () => {
  // Postgres refuses half an emoji and NUL in jsonb: then nothing is saved.
  const storable = (v) => { const t = JSON.stringify(v); expect(t).not.toMatch(/\\u0000|\\ud[89a-f]/i); return t; };
  const emoji = '😀';
  it.each([
    ['half an emoji as an entity', { product_name_en: 'Ghee &#55357;' }, (i) => expect(i.name).toBe('Ghee')],
    ['half an emoji as it is', { product_name_en: 'Ghee \ud83d', brands: '\ude00Milma', quantity: '200 ml\ud83d' }, (i) => expect([i.name, i.brand, i.pack_size]).toEqual(['Ghee', 'Milma', '200 ml'])],
    ['an emoji on the name limit', { product_name_en: 'a'.repeat(299) + emoji }, (i) => expect(i.name).toBe('a'.repeat(299))],
    ['an emoji on the brand limit', { brands: 'b'.repeat(119) + emoji }, (i) => expect(i.brand).toBe('b'.repeat(119))],
    ['an emoji on the size limit', { quantity: 'c'.repeat(59) + emoji }, (i) => expect(i.pack_size).toBe('c'.repeat(59))],
    ['an emoji where the text is first cut', { product_name_en: 'a ' + ' '.repeat(1997) + emoji }, (i) => expect(i.name).toBe('a')],
    ['NUL in the name', { product_name_en: 'Gh\u0000ee &#0;' }, (i) => expect(i.name).toBe('Gh ee')],
    ['NUL and half an emoji in a tag', { categories_tags: ['en:ghee', 'en:\u0000x', 'en:\ud83d', '', 'fr:café'] }, (i) => expect(i.source_categories).toEqual(['en:ghee', 'fr:café'])],
    ['NUL in the picture address', { image_front_url: 'https://images.example.test/\u0000.jpg' }, (i) => expect(i.image_source_url).toBe(null)],
    ['half an emoji in the picture address', { image_front_url: 'https://images.example.test/\ud83d' }, (i) => expect(i.image_source_url).toBe(null)],
  ])('%s', async (_, over, check) => {
    const { ask, seen } = setup({ sites: { [FOOD]: KNOWN(over) } });
    const got = await ask();
    expect(got.status).toBe('found');
    storable(got.item);
    const [, outcome, item] = seen.finished[0];
    expect(outcome).toBe('FOUND');
    storable(item);
    check(item);
  });
  it('the shown name is cut between characters too', () => {
    expect(displayName({ name: 'a'.repeat(NAME_MAX - 1) + emoji })).toBe('a'.repeat(NAME_MAX - 1));
  });
  it.each([['FOUND', KNOWN()], ['MISS', UNKNOWN]])('%s cannot be saved: the claim is closed as a failure', async (outcome, site) => {
    const calls = [];
    const { ask, seen } = setup({ sites: { [FOOD]: site }, finish: async (...a) => { calls.push(a); return a[1] === 'ERROR' ? { data: 'kept', error: null } : { data: null, error: { code: '22P05', message: 'no' } }; } });
    await ask();
    expect(calls.map((c) => c[1])).toEqual([outcome, 'ERROR']);
    expect(calls[1]).toEqual([CODE, 'ERROR', null, 'not_saved']);
    expect(seen.errors).toHaveLength(1);
  });
});

describe('an item we hid', () => {
  const old = { source: 'OFF_BEAUTY', name: 'Balm', brand: null, pack_size: null, category_key: null, source_url: 'https://example.test' };
  const hidden = async () => ({ data: 'hidden', error: null });
  it('is never shown by the refresh that finds it', async () => {
    expect(await setup({ sites: { [FOOD]: KNOWN() }, finish: hidden }).ask()).toEqual({ http: 200, status: 'not_found', code: CODE });
  });
  it('another site\'s kept answer is shown instead, also when saving fails', async () => {
    for (const finish of [hidden, async () => ({ data: null, error: { code: 'X', message: 'x' } })]) {
      expect((await setup({ sites: { [FOOD]: KNOWN() }, begin: { status: 'fetch', item: old }, finish }).ask()).item.name).toBe('Balm');
    }
  });
});

describe('the answer is about another code', () => {
  it.each([
    ['another product', KNOWN(), '8900000000029'],
    ['the two codes differ', () => reply({ code: CODE, product: { code: '8900000000029', product_name: 'Ghee' } }), CODE],
    ['no code at all', () => reply({ product: { product_name: 'Ghee' } }), CODE],
    ['another code unknown', UNKNOWN, '8900000000029'],
  ])('%s: a failure, not a find', async (_, site, barcode) => {
    const { ask, seen } = setup({ sites: { [FOOD]: site } });
    expect((await ask(barcode)).status).toBe('try_later');
    expect(seen.finished[0][1]).toBe('ERROR');
    expect(seen.finished[0][3]).toMatch(/^OFF_FOOD: wrong_code/);
  });
  it('after being sent on', async () => {
    const { ask, seen } = setup({ sites: { [FOOD]: () => reply('', 302, { Location: `https://${BEAUTY}/api/v3.6/product/1` }), [BEAUTY]: KNOWN({ code: '8900000000029' }) } });
    expect((await ask()).status).toBe('try_later');
    expect(seen.finished[0][3]).toContain('OFF_BEAUTY: wrong_code');
  });
  it('leading zeros do not count', async () => {
    const { ask } = setup({ sites: { [FOOD]: () => reply({ code: '12345678905', product: { code: '012345678905', product_name: 'Ghee' } }) } });
    expect((await ask('012345678905')).status).toBe('found');
  });
});

describe('the contact never reaches a log or the database', () => {
  const leak = (where) => { throw new TypeError(`bad header: User-Agent bookledger/1.0 (contact-goes-here) ${where}`); };
  const body = () => new Response(new ReadableStream({ pull() { leak('body'); } }), { status: 200 });
  it.each([['no connection', () => leak('fetch'), 'refused'], ['the reply breaks off', body, 'bad_body'], ['not JSON', () => reply('x'), 'bad_body'], ['slow', SLOW, 'timeout'],
    ['HTTP 500', () => reply('', 500), 'bad_status_500'], ['sent elsewhere', () => reply('', 302, { Location: 'https://evil.example.test/' }), 'redirected']])('%s', async (_, site, reason) => {
    const { ask, seen } = setup({ sites: { [FOOD]: site } });
    await ask();
    expect(seen.finished[0][3]).toBe(`OFF_FOOD: ${reason}`);
    expect(JSON.stringify([seen.log, seen.errors, seen.finished])).not.toContain('contact-goes-here');
  });
  it('nor from the database client or anything unforeseen', async () => {
    const message = 'fetch failed contact-goes-here';
    for (const over of [{ begin: null }, { shopOf: async () => ({ data: null, error: { message } }) }, { finish: async () => ({ data: null, error: { message, code: '' } }) }, { signedIn: async () => { throw new Error(message); } }]) {
      const { ask, seen } = setup({ sites: { [FOOD]: KNOWN() }, ...over });
      await ask();
      expect(seen.errors.length).toBeGreaterThan(0);
      expect(JSON.stringify(seen.errors)).not.toContain('contact-goes-here');
    }
  });
});

describe('who may ask, and when nothing is asked', () => {
  const quiet = (seen) => { expect(seen.asked).toEqual([]); expect(seen.finished).toEqual([]); };
  it('signed out', async () => {
    const { ask, seen } = setup();
    expect(await ask(CODE, '')).toEqual({ http: 401, error: 'not_signed_in' });
    expect(await ask(CODE, 'anon-key')).toEqual({ http: 401, error: 'not_signed_in' });
    expect(seen.begun).toEqual([]); quiet(seen);
  });
  it('no active shop; the shop check fails', async () => {
    const none = setup({ shopOf: async () => ({ data: null, error: null }) });
    expect(await none.ask()).toEqual({ http: 403, error: 'no_active_shop' }); quiet(none.seen);
    const down = setup({ shopOf: async () => ({ data: null, error: { message: 'down' } }) });
    expect((await down.ask()).http).toBe(500); quiet(down.seen);
    expect(down.seen.errors[0][0]).toBe('shop_check_failed');
  });
  it.each([[{ contact: undefined }], [{ contact: ' ' }], [{ on: 'off' }], [{ on: 'FALSE' }]])('off: %j', async (over) => {
    const { ask, seen } = setup(over);
    expect(await ask()).toEqual({ http: 200, status: 'off', code: null });
    expect(seen.begun).toEqual([]); quiet(seen);
  });
  it('not a code to look up; no barcode', async () => {
    const { ask, seen } = setup();
    expect(await ask('2901234567896')).toEqual({ http: 200, status: 'not_eligible', code: null });
    expect((await ask(null)).http).toBe(400);
    expect(seen.begun).toEqual([]); quiet(seen);
  });
  it.each([['busy', 'try_later'], ['limit', 'limit'], ['miss', 'not_found']])('the database says %s: %s', async (status, want) => {
    const { ask, seen } = setup({ begin: { status } });
    expect(await ask()).toEqual({ http: 200, status: want, code: CODE }); quiet(seen);
  });
  const kept = { source: 'OFF_BEAUTY', name: 'Soap', brand: 'Kept', pack_size: '75 g', category_key: null, source_url: 'https://example.test' };
  it('a kept answer, with no category', async () => {
    const { ask, seen } = setup({ begin: { status: 'hit', item: kept } });
    expect((await ask()).item).toMatchObject({ display_name: 'Kept Soap 75 g', category_key: null, category_label: null, source_label: 'Open Beauty Facts' });
    quiet(seen);
  });
  it('a refresh that fails or finds nothing gives the old answer', async () => {
    for (const site of [SLOW, UNKNOWN]) {
      const { ask } = setup({ sites: { [FOOD]: site }, begin: { status: 'fetch', item: kept } });
      expect((await ask()).item.display_name).toBe('Kept Soap 75 g');
    }
  });
  it('12 digits are asked for as 13', async () => {
    const { ask, seen } = setup();
    expect((await ask('012345678905')).code).toBe('0012345678905');
    expect(seen.begun).toEqual([['0012345678905', 'shop-1']]);
  });
  it('the database fails: said and logged; a failed save still answers this shop', async () => {
    const a = setup({ begin: null });
    expect(await a.ask()).toEqual({ http: 500, error: 'lookup_failed' });
    expect(a.seen.errors[0][0]).toBe('begin_failed');
    const b = setup({ sites: { [FOOD]: KNOWN() }, finish: async () => ({ data: null, error: { code: '22P05', message: 'refused' } }) });
    expect((await b.ask()).status).toBe('found');
    expect(b.seen.errors.map((e) => e[1])).toEqual(['FOUND', 'ERROR'].map((outcome) => ({ code: CODE, outcome, message: '22P05 refused' })));
  });
  it('OPTIONS and GET', async () => {
    expect((await handle(new Request('https://x.test', { method: 'OPTIONS' }), {})).status).toBe(200);
    expect((await handle(new Request('https://x.test'), {})).status).toBe(405);
  });
});
