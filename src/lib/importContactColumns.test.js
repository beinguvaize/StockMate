import { describe, it, expect } from 'vitest';
import { resolveHeaders, PARTY_COLUMNS } from './importSheet';
import { clientPhone } from './clientPhone';

// Made-up sheets.
const labels = [{ key: 'name', label: 'Name' }, { key: 'phone', label: 'Phone' }, { key: 'gstin', label: 'GSTIN' }];
const map = (rows) => resolveHeaders(Object.keys(rows[0]), PARTY_COLUMNS, labels, rows).headerToKey;

describe('a "Contact" column in a client sheet', () => {
  it('is not the phone when the sheet has a mobile column after it', () => {
    expect(map([{ Name: 'A', Contact: 'Ravi', Mobile: '9000000001' }])).toEqual({ Name: 'name', Mobile: 'phone' });
    expect(map([{ Name: 'A', Contact: '9000000009', Mobile: '9000000001' }])).toEqual({ Name: 'name', Mobile: 'phone' });
  });
  it('is not the phone when it holds names', () => {
    expect(map([{ Name: 'A', Contact: 'Ravi Kumar' }, { Name: 'B', Contact: 'Meena' }, { Name: 'C', Contact: '' }]))
      .toEqual({ Name: 'name' });
  });
  it('is the phone when it holds numbers', () => {
    expect(map([{ Name: 'A', Contact: 9000000001 }, { Name: 'B', Contact: '+91 90000 00002' }, { Name: 'C', Contact: '' }]))
      .toEqual({ Name: 'name', Contact: 'phone' });
  });
});

describe('a column that holds nothing', () => {
  it('does not win over a Contact column full of numbers', () => {
    expect(map([{ Name: 'A', Phone: '', Contact: '9000000001' }, { Name: 'B', Phone: '', Contact: '9000000002' }]))
      .toEqual({ Name: 'name', Contact: 'phone' });
  });
  it('does not win over another column of the same kind', () => {
    expect(map([{ Name: 'A', Phone: '', Mobile: '9000000001' }])).toEqual({ Name: 'name', Mobile: 'phone' });
    expect(map([{ Name: 'A', 'GST No': '', GSTIN: 'applied for' }])).toEqual({ Name: 'name', GSTIN: 'gstin' });
  });
  it('is still matched when it is the only one', () => {
    expect(map([{ Name: 'A', Phone: '' }])).toEqual({ Name: 'name', Phone: 'phone' });
    expect(map([{ Name: 'A', Phone: '', Contact: 'Ravi' }])).toEqual({ Name: 'name', Phone: 'phone' });
  });
});

describe('two GSTIN columns', () => {
  const g = '32AAAAA0000A1Z5';
  it('takes the one holding a GSTIN, whichever comes first', () => {
    expect(map([{ Name: 'A', GSTIN: '', 'GST No': g }])).toEqual({ Name: 'name', 'GST No': 'gstin' });
    expect(map([{ Name: 'A', 'GST No': 'Yes', GSTIN: g }])).toEqual({ Name: 'name', GSTIN: 'gstin' });
  });
  it('keeps the first when neither or both do', () => {
    expect(map([{ Name: 'A', 'GST No': g, GSTIN: g }])).toEqual({ Name: 'name', 'GST No': 'gstin' });
    expect(map([{ Name: 'A', 'GST No': '', GSTIN: '' }])).toEqual({ Name: 'name', 'GST No': 'gstin' });
  });
});

describe('an old row with a number in contact', () => {
  it('counts one phone number, written any usual way', () => {
    for (const n of ['9000000001', '+91 90000 00002', '0484-234 5678', '(090) 0000 0003']) {
      expect(clientPhone({ contact: n })).toBe(n);
    }
  });
  it('does not count an address or two numbers', () => {
    for (const n of ['Shop 12, 560001 4455', '12, 560001 4455', '9000000001 / 9000000002', '9000000001 9000000002']) {
      expect(clientPhone({ contact: n })).toBe('');
    }
  });
  it('takes the one number out of a contact with a word beside it', () => {
    for (const c of ['9000000001 Ravi', 'Mob: 9000000001', 'Ravi - 9000000001.', 'Ph.9000000001']) {
      expect(clientPhone({ contact: c })).toBe('9000000001');
    }
    expect(clientPhone({ contact: 'Meena +91 90000 00002' })).toBe('+91 90000 00002');
  });
  it('leaves no stray bracket around the number', () => {
    for (const c of ['Ravi (9000000001)', '(9000000001)', 'Ravi (9000000001']) {
      expect(clientPhone({ contact: c })).toBe('9000000001');
    }
    expect(clientPhone({ contact: 'Meena (+91 90000 00002)' })).toBe('+91 90000 00002');
    expect(clientPhone({ contact: '(090) 0000 0003' })).toBe('(090) 0000 0003');
  });
});
