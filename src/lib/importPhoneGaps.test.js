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

describe('words that are never a contact person', () => {
  it.each(['NA', 'N/A', 'n.a.', 'nil', 'None', 'NULL', '-', 'M/s.', 'Mr', 'Mr.', 'Mrs', 'Dr.', 'Shri', 'Messrs', 'M/s. Asha & Co'])('%j', (t) => {
    expect(personIn(t)).toBe('');
  });
  it('a title with a name stays whole', () => {
    expect(personIn('Mr. Ravi')).toBe('Mr. Ravi');
    expect(personIn('Dr Nair')).toBe('Dr Nair');
  });
});

describe('an STD number is one number, not a date and a time', () => {
  const planned = (cell) => planPhones([{ phone: cell }], [{ Contact: cell }], ['Contact'], { Contact: 'phone' }).rows[0].phone;
  it.each(['05-12-2026 930', '01-12-2026 1030', '09-12-2026 930', '9-12-2026 0930', '24.12.2026 930'])('%j is not a phone', (cell) => {
    expect(planned(cell)).toBe('');
  });
  it.each(['0484-234 5678', '(0484) 2345678', '04842345678', '080 2345 6789', '0612-2345678', '0612 2012 345'])('%j is', (cell) => {
    expect(planned(cell)).toBe(cell);
  });
});

describe('a date written without marks', () => {
  it('is not kept as a number with an STD code', () => {
    const rows = planPhones([{ phone: '06122026 930' }], [{ Contact: '06122026 930' }], ['Contact'], { Contact: 'phone' }).rows;
    expect(rows[0].phone).toBe('');
  });
});

describe('a firm in the Contact Person column', () => {
  const planned = (person, cell) => planPhones(
    [{ phone: cell }], [{ Contact: cell, 'Contact Person': person }],
    ['Contact', 'Contact Person'], { Contact: 'phone' },
  );
  it.each(['M/s. Bala', 'M/S Bala Stores', 'Messrs Bala', '(M/s. Bala)'])('%j is not the contact person', (firm) => {
    const { rows, people } = planned(firm, '9000000001');
    expect(rows[0].contact).toBeUndefined();
    expect(people).toEqual([]);
  });
  it('the name beside the number is used instead', () => {
    expect(planned('M/s. Bala', 'Ravi 9000000001').rows[0].contact).toBe('Ravi');
  });
});
