import { describe, it, expect } from 'vitest';
import {
  EMPTY_ADDRESS, joinAddress, partsForServer, hasAddressParts, isOlderShopAddress,
  addressFormFrom, addressReadLines, settingsAddressErrors,
} from './setupFlow';
import { buildEwayJSON, shopPincode, shopCity } from './ewayBill';

/** The shop address after setup (approved address-01 to 05, 20261206). */

const withParts = {
  address: '14, 2nd Cross, Jayanagar, Near Ashoka Pillar, Bengaluru - 560041',
  address_line1: '14, 2nd Cross', address_area: 'Jayanagar', address_landmark: 'Near Ashoka Pillar',
  address_city: 'Bengaluru', address_pin: '560041', state: 'Karnataka', state_code: '29',
};
const older = {
  address: '14, 2nd Cross, Jayanagar, Bengaluru, Karnataka 560041',
  address_line1: null, address_area: null, address_landmark: null, address_city: null, address_pin: null, state: 'Karnataka',
};
const noColumns = { address: 'One line', state: 'Kerala' };

describe('feature detection', () => {
  it('only a row that carries the columns counts', () => {
    expect(hasAddressParts(withParts)).toBe(true);
    expect(hasAddressParts(older)).toBe(true);
    expect(hasAddressParts(noColumns)).toBe(false);
    expect(hasAddressParts(null)).toBe(false);
  });
  it('an older shop is one with a line and no parts, on a server that keeps parts', () => {
    expect(isOlderShopAddress(older)).toBe(true);
    expect(isOlderShopAddress(withParts)).toBe(false);
    expect(isOlderShopAddress(noColumns)).toBe(false);
    expect(isOlderShopAddress({ ...older, address: '' })).toBe(false);
  });
});

describe('the edit form', () => {
  it('starts from the parts', () => {
    expect(addressFormFrom(withParts)).toEqual({ line1: '14, 2nd Cross', area: 'Jayanagar', landmark: 'Near Ashoka Pillar', city: 'Bengaluru', pin: '560041' });
  });
  it('an older shop: the old line goes unchanged into the street line, nothing guessed', () => {
    expect(addressFormFrom(older)).toEqual({ ...EMPTY_ADDRESS, line1: older.address });
  });
  it('sends tidy parts that join to the same line the server derives', () => {
    const p = partsForServer({ line1: '  14,  2nd\nCross, ', area: ',Jayanagar ,', landmark: ' ', city: 'Bengaluru ', pin: ' 560041 ' });
    expect(p).toEqual({ line1: '14, 2nd Cross', area: 'Jayanagar', landmark: '', city: 'Bengaluru', pin: '560041' });
    // Same string as shop_address_line (supabase/tests/shop_address_parts_test.sql, case LINE).
    expect(joinAddress(p)).toBe('14, 2nd Cross, Jayanagar, Bengaluru - 560041');
  });
});

describe('the read view', () => {
  it('three lines as the bill prints the parts, landmark on its own line', () => {
    expect(addressReadLines(withParts)).toEqual({ first: '14, 2nd Cross, Jayanagar', landmark: 'Near Ashoka Pillar', last: 'Bengaluru 560041, Karnataka' });
  });
  it('no landmark, no landmark line', () => {
    expect(addressReadLines({ ...withParts, address_landmark: null }).landmark).toBe('');
  });
  it('an older shop has no lines (the old line is shown instead)', () => {
    expect(addressReadLines(older)).toBeNull();
  });
});

describe('the checks, in the Settings words (address-04)', () => {
  const ok = addressFormFrom(withParts);
  it('a full address passes', () => expect(settingsAddressErrors(ok)).toEqual({}));
  it('missing city and a 5-digit PIN: two marked fields', () => {
    const e = settingsAddressErrors({ ...ok, city: '', pin: '56004' });
    expect(e).toEqual({ city: 'Add the city. It prints on every bill.', pin: 'PIN code must be 6 digits. This has 5.' });
  });
  it('an older shop cannot be saved until City and PIN are added', () => {
    const e = settingsAddressErrors(addressFormFrom(older));
    expect(Object.keys(e).sort()).toEqual(['area', 'city', 'pin']);
  });
  it('the landmark stays optional', () => expect(settingsAddressErrors({ ...ok, landmark: '' })).toEqual({}));
});

describe('e-way bill from the parts', () => {
  const inv = { invoice_number: 'INV-1', items: [] };
  it('From pincode and place come from the parts', () => {
    expect(shopPincode(withParts)).toBe('560041');
    expect(shopCity(withParts)).toBe('Bengaluru');
    const b = buildEwayJSON(inv, withParts, {}, {}).billLists[0];
    expect(b.fromPincode).toBe(560041);
    expect(b.fromPlace).toBe('Bengaluru');
    expect(b.fromAddr1).toBe('14, 2nd Cross');
    expect(b.fromAddr2).toBe('Jayanagar, Near Ashoka Pillar');
  });
  it('a pincode typed in the form still wins', () => {
    expect(buildEwayJSON(inv, withParts, {}, { fromPincode: '110001' }).billLists[0].fromPincode).toBe(110001);
  });
  it('without parts: the one line and the older keys, as before', () => {
    const b = buildEwayJSON(inv, { ...noColumns, pin_code: '682001' }, {}, {}).billLists[0];
    expect(b.fromAddr1).toBe('One line');
    expect(b.fromAddr2).toBe('');
    expect(b.fromPincode).toBe(682001);
    expect(b.fromPlace).toBe('Kerala');
  });
});
