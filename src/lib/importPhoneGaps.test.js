import { describe, it, expect } from 'vitest';
import { readFileSync } from 'fs';
import { resolveHeaders, planPhones, personIn, PARTY_COLUMNS } from './importSheet';
import { applyMapping, defaultMapping } from './importMapping';

// Made-up sheets.
const cols = [{ key: 'name', label: 'Name' }, { key: 'phone', label: 'Phone' }, { key: 'email', label: 'Email' }];
/** The rows the importer would save, with the columns it guesses (or `remap`). */
const phones = (raw, remap = {}) => {
  const headers = Object.keys(raw[0]);
  const mapping = { ...defaultMapping(headers, resolveHeaders(headers, PARTY_COLUMNS, cols, raw).headerToKey, cols), ...remap };
  return planPhones(applyMapping(raw, mapping), raw, headers, mapping).rows.map((r) => r.phone ?? '');
};

describe('a client whose Phone cell is empty', () => {
  it('takes the number from Contact: Phone filled for one, Contact for all', () => {
    expect(phones([
      { Name: 'A', Phone: '9000000001', Contact: '9000000011' },
      { Name: 'B', Phone: '', Contact: '9000000002' },
      { Name: 'C', Phone: '', Contact: 'Mob: 9000000003' },
    ])).toEqual(['9000000001', '9000000002', '9000000003']);
  });
  it('takes it from a second phone column, ahead of Contact', () => {
    expect(phones([
      { Name: 'A', Phone: '9000000001', Contact: '', Mobile: '' },
      { Name: 'B', Phone: '', Contact: '9000000022', Mobile: 9000000002 },
    ])).toEqual(['9000000001', '9000000002']);
  });
  it('stays empty when Contact holds no plain number', () => {
    expect(phones([
      { Name: 'A', Phone: '9000000001', Contact: '' },
      { Name: 'B', Phone: '', Contact: 'Flat 4, 9000000001' },
      { Name: 'C', Phone: '', Contact: 'Ravi Kumar' },
      { Name: 'D', Phone: '', Contact: '9000000002 / 9000000003' },
    ])).toEqual(['9000000001', '', '', '']);
  });
  it('is not filled from a column the user gave to another field', () => {
    expect(phones([{ Name: 'A', Phone: '', Mobile: '9000000001', Contact: '9000000002' }], { Mobile: 'email', Phone: 'phone', Contact: '' }))
      .toEqual(['9000000002']);
  });
  it('is not filled when the user takes Phone out altogether', () => {
    expect(phones([{ Name: 'A', Phone: '9000000001', Contact: '9000000002' }], { Phone: '' })).toEqual(['']);
  });
});

describe('text beside a number that may be a contact person', () => {
  it.each(['Ravi', 'Meena Kumari', 'K. P. Nair', "D'Souza", 'രവി'])('%s is a name', (t) => {
    expect(personIn(t)).toBe(t);
  });
  it.each(['Flat 4,', 'Shop', 'Door 98', 'A/c', 'A/c Ravi', 'MG Road', 'Anna Nagar', 'Near Temple', 'Kochi, Kerala', 'Ravi 2', 'Mob:', 'Ph no', 'M', ''])('%j is not', (t) => {
    expect(personIn(t)).toBe('');
  });
});
