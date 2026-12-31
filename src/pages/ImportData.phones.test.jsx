import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../test/miniDom.js';

/** Client import, the whole screen: where each phone number comes from, seen before saving. Made-up sheets. */
const sheet = { raw: [] };
vi.mock('xlsx', () => ({ read: () => ({ SheetNames: ['s'], Sheets: { s: {} } }), utils: { sheet_to_json: () => sheet.raw } }));
const restInsert = vi.fn(async () => ({ error: null }));
vi.mock('../lib/supabase', () => ({ restInsert: (...a) => restInsert(...a), restRpc: vi.fn() }));
vi.mock('../context/TenantContext', () => ({ useTenant: () => ({ currentTenantId: 't1' }) }));
vi.mock('../lib/shopTextStyle', () => ({ getShopTextStyle: () => 'as_typed' }));
vi.mock('react-router-dom', () => ({ useNavigate: () => () => {} }));

globalThis.React = React;

let dom; let root; let act;
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.document.body, pred)[0] || walk(dom.container, pred)[0];
const all = (pred) => walk(dom.container, pred);
const text = () => dom.container.textContent;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const press = async (start) => act(async () => { props(find((n) => n.nodeName === 'BUTTON' && n.textContent.trim().startsWith(start))).onClick({}); });
const box = () => find((n) => n.nodeName === "INPUT" && props(n)?.type === "checkbox");
const tick = async (on) => act(async () => { props(box()).onChange({ target: { checked: on } }); });
const bodyRows = () => all((n) => n.nodeName === 'TR' && n.parentNode.nodeName === 'TBODY');
const notRead = () => (all((n) => n.nodeName === 'DIV' && / not read:/.test(n.textContent)).pop()?.textContent || '');
const saved = () => restInsert.mock.calls.map(([, p]) => [p.name, p.phone, p.contact ?? null]);

const open = async (raw) => {
  sheet.raw = raw;
  const { createRoot } = await import('react-dom/client');
  const { default: ImportData } = await import('./ImportData.jsx');
  root = createRoot(dom.container);
  await act(async () => { root.render(<ImportData />); });
  const file = find((n) => n.nodeName === "INPUT" && props(n)?.type === "file");
  await act(async () => { await props(file).onChange({ target: { files: [{ name: 'clients.xlsx' }] } }); await new Promise((r) => setTimeout(r, 0)); });
};

beforeEach(async () => {
  dom = installMiniDom();
  // react-dom reads select.options, which the mini DOM does not have.
  const make = dom.document.createElement.bind(dom.document);
  dom.document.createElement = (tag, ...rest) => {
    const el = make(tag, ...rest);
    if (String(tag).toLowerCase() === 'select') {
      Object.defineProperty(el, 'options', { get() { return el.childNodes.filter((c) => c.nodeName === 'OPTION'); } });
    }
    return el;
  };
  globalThis.FileReader = class { readAsArrayBuffer() { this.onload({ target: { result: new ArrayBuffer(0) } }); } };
  ({ act } = await import('react'));
  restInsert.mockClear();
});
afterEach(async () => { await act(async () => root?.unmount()); root = null; delete globalThis.FileReader; dom.cleanup(); });

const num = (i) => `90000000${String(i).padStart(2, '0')}`;
// Phone filled for the first client only, Contact for all the others.
const gaps = (n) => Array.from({ length: n }, (_, i) => ({ Name: `C${i}`, Phone: i ? '' : num(99), Contact: i ? num(i) : '' }));

describe('empty phones taken from Contact', () => {
  it('is a ticked box with the number of rows, and Contact is not called unread', async () => {
    await open(gaps(13));
    expect(props(box()).checked).toBe(true);
    expect(text()).toContain('Use Contact for the empty phones (12 rows)');
    expect(notRead()).toBe('');
    expect(text()).toContain('3 of 3 columns will be read');
    expect(text()).toContain('Empty phones');
  });
  it('unticked, fills nothing and Contact is listed as not read', async () => {
    await open(gaps(3));
    await tick(false);
    expect(text()).toContain('Use Contact for the empty phones (2 rows)');
    expect(notRead()).toContain('Contact');
    await press('Check'); await press('Import');
    expect(saved()).toEqual([['C0', num(99), null], ['C1', null, null], ['C2', null, null]]);
  });
  it('shows every filled row before saving, not only the first ten', async () => {
    await open(gaps(25));
    await press('Check');
    expect(bodyRows()).toHaveLength(10);
    await press('Filled from Contact');
    expect(bodyRows()).toHaveLength(24);
    await press('Import');
    expect(saved()[24]).toEqual(['C24', num(24), null]);
  });
  it('takes only a single mobile', async () => {
    await open([{ Name: 'A', Phone: num(1), Contact: '' }, { Name: 'B', Phone: '', Contact: 'Flat 4 9000000002' }]);
    expect(box()).toBeFalsy();
    await press('Check'); await press('Import');
    expect(saved()[1]).toEqual(['B', null, null]);
  });
});

describe('Contact itself as the Phone column', () => {
  const rows = [
    { Name: 'A', Contact: num(1) },
    { Name: 'B', Contact: 'Mob: 9000000002' },
    { Name: 'C', Contact: 'Flat 4, 9000000003' },
    { Name: 'D', Contact: '1) 9000000004' },
    { Name: 'E', Contact: '0484-234 5678' },
    { Name: 'F', Contact: 'Ravi (9000000006)' },
    { Name: 'G', Contact: num(7) },
    { Name: 'H', Contact: num(8) },
    { Name: 'I', Contact: num(9) },
    { Name: 'J', Contact: num(10) },
    { Name: 'K', Contact: num(11) },
    { Name: 'L', Contact: 'Meena' },
    { Name: 'M', Contact: 'Shop Lane - 9000000013' },
    { Name: 'N', Contact: 'Door 98, MG Road' },
  ];
  const by = () => Object.fromEntries(saved().map(([n, phone, contact]) => [n, [phone, contact]]));

  it('saves the number, keeps a name beside it, and keeps no other text', async () => {
    await open(rows);
    await press('Check'); await press('Import');
    expect(by()).toMatchObject({
      A: [num(1), null], B: ['9000000002', null], E: ['0484-234 5678', null],
      F: ['9000000006', 'Ravi'], L: [null, 'Meena'],
      C: [null, null], D: [null, null], M: ['9000000013', null], N: [null, null],
    });
  });

  it('counts and shows, before saving, the text that is not imported', async () => {
    await open(rows);
    expect(text()).toContain('4 rows: Contact is not a phone number');
    expect(text()).toContain('4 rows have text in Contact that will not be imported');
    await press('Check');
    await press('Phone left empty');
    expect(bodyRows()).toHaveLength(4);
    expect(text()).toContain('Not imported: Flat 4, 9000000003');
    expect(text()).toContain('Kept as contact: Meena');
    await press('Text not imported');
    expect(bodyRows()).toHaveLength(4);
    expect(text()).toContain('Not imported: Shop Lane - 9000000013');
  });

  it('a Contact Person column supplies the person, and the name beside the number does not replace it', async () => {
    await open([
      { Name: 'A', Contact: 'Ravi 9000000001', 'Contact Person': 'Suresh' },
      { Name: 'B', Contact: 'Ravi 9000000002', 'Contact Person': '' },
    ]);
    // Cells with names are not "mostly numbers": the user picks Contact as the phone.
    await act(async () => { props(find((n) => n.getAttribute?.('aria-label') === 'Field for Contact')).onChange({ target: { value: 'phone' } }); });
    expect(notRead()).toBe('');
    await press('Check'); await press('Import');
    expect(saved()).toEqual([['A', '9000000001', 'Suresh'], ['B', '9000000002', 'Ravi']]);
  });

  it('leaves a column the sheet calls Phone as typed', async () => {
    await open([{ Name: 'A', Phone: 'Flat 4, 9000000003' }]);
    await press('Check'); await press('Import');
    expect(saved()).toEqual([['A', 'Flat 4, 9000000003', null]]);
  });
});

const pick = async (header, value) => act(async () => { props(find((n) => n.getAttribute?.('aria-label') === `Field for ${header}`)).onChange({ target: { value } }); });
const options = (header) => walk(find((n) => n.getAttribute?.('aria-label') === `Field for ${header}`), (n) => n.nodeName === 'OPTION').map((o) => o.textContent);

describe('a contact person is listed, and can be refused', () => {
  it('"Kept as contact" lists every such row, not only the first ten', async () => {
    await open(Array.from({ length: 25 }, (_, i) => ({ Name: `C${i}`, Contact: i < 12 ? num(i) : `Ravi ${num(i)}` })));
    await pick('Contact', 'phone');
    await press('Check');
    await press('Kept as contact');
    expect(bodyRows()).toHaveLength(13);
  });

  it('"Do not import" on a column filling phones unticks the box and stays chosen', async () => {
    await open(gaps(3));
    expect(options('Contact')).toContain('Do not import');
    await pick('Contact', '');
    expect(props(box()).checked).toBe(false);
    expect(notRead()).toContain('Contact');
    expect(text()).not.toContain('Empty phones');
    await press('Check'); await press('Import');
    expect(saved().map((r) => r[1])).toEqual([num(99), null, null]);
  });

  it('the same for a column set to another field and back to "Do not import"', async () => {
    await open(gaps(3));
    await tick(false);
    await tick(true);
    await pick('Contact', 'email');
    await pick('Contact', '');
    expect(props(box()).checked).toBe(false);
  });

  it('a Contact Person column in use can be refused, and taken back', async () => {
    await open([{ Name: 'A', Contact: num(1), 'Contact Person': 'Suresh' }, { Name: 'B', Contact: `Ravi ${num(2)}`, 'Contact Person': 'Anil' }]);
    await pick('Contact', 'phone');
    expect(options('Contact Person')).toContain('Do not import');
    await pick('Contact Person', '');
    expect(notRead()).toContain('Contact Person');
    expect(options('Contact Person')).toContain('Contact person');
    await press('Check'); await press('Import');
    expect(saved()).toEqual([['A', num(1), null], ['B', num(2), 'Ravi']]);
  });

  it('never takes "NA" or a bare title from either column', async () => {
    await open([{ Name: 'A', Contact: `N/A ${num(1)}`, 'Contact Person': 'NA' }, { Name: 'B', Contact: num(2), 'Contact Person': 'M/s.' }]);
    await pick('Contact', 'phone');
    await press('Check'); await press('Import');
    expect(saved()).toEqual([['A', num(1), null], ['B', num(2), null]]);
  });
});
