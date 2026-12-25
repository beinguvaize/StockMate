import { describe, it, expect } from 'vitest';
import { clientPhone, phoneIn } from './clientPhone';

// Made-up numbers. A number guessed out of free text feeds a WhatsApp link:
// when in doubt there is no number, never a guess.
describe('a phone number guessed out of free text', () => {
  it.each([
    'Flat 4 9000000001', 'Shop 12 9000000001', 'Flat 4, 9000000001', '9000000001-02',
    'Ravi 2 9000000001', '1) 9000000001', '9000000001 (2)', 'Aadhaar 1234 5678 9012',
    '9187 6543 2109', '24-12-2026 1030', '9000000001 9000000002', '9000000001 / 9000000002',
    '9000000001 ext 2', '0484-234 5678', '5600014455', '900000001', '+9000000001',
    '90000 00001 +91', '09-12-2026 930', 'Ravi', '', null,
  ])('gives nothing for %j', (cell) => {
    expect(phoneIn(cell)).toBe('');
  });

  it.each([
    ['9000000001', '9000000001'], ['90000-00001', '90000-00001'], ['90000.00001', '90000.00001'],
    ['09000000001', '09000000001'], ['919000000001', '919000000001'], ['+91 90000 00002', '+91 90000 00002'],
    ['Ravi (9000000001)', '9000000001'], ['Mob: 9000000003', '9000000003'], ['(090) 0000 0003', '(090) 0000 0003'],
    ['Ph.9000000001', '9000000001'], ['Ravi - 9000000001.', '9000000001'], ['Meena (+91 90000 00002)', '+91 90000 00002'],
  ])('reads %j as %j', (cell, number) => {
    expect(phoneIn(cell)).toBe(number);
  });

  // Country-code numbers whose third and fourth digits are 19 or 20.
  it.each([
    '+91-98-20123456', '91-98-20123456', '+91-98-2012-3456', '+91.98.2012.3456',
    '+91 98 1912 3456', '0-98-20123456', '098-2012-3456', '91-70-19123456',
    '098765 43210', '090000 00001', '0612 2012 345', '0612-2012-345', '0 90000 00001', '08000 012345',
  ])('reads %j, which is not a date', (cell) => {
    expect(phoneIn(cell)).toBe(cell);
  });

  // A date with an amount or a time behind it.
  it.each([
    '09-12-26 45000', '9-12-26 500.00', '9.12.26 12500', '09-12-26 10.300', '09 12 2026 930',
    '09 - 12 - 2026 930', '09-12 2026 930', '06122026 930', '09/12/2026 930', 'dt 9-12-2026 930',
    '08122026 9.30', '081226 45000', '0 912 2026 930', '8122026 930', '0612 2026 930',
  ])('refuses the date %j', (cell) => {
    expect(phoneIn(cell)).toBe('');
  });

  it('leaves a number typed into the Phone field as it is', () => {
    expect(clientPhone({ phone: '0484-234 5678', contact: '9000000001' })).toBe('0484-234 5678');
  });
});
