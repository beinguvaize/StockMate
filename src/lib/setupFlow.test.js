import { describe, it, expect } from 'vitest';
import {
  SETUP_STEPS, SETUP_PLANS, canContinue, canCreate, filterStates, planLabel, welcomeIncludes,
  ONBOARD_STEPS, rowState, EMPTY_ADDRESS, ADDRESS_MAX, joinAddress, addressErrors, addressOk, billsLine,
} from './setupFlow';
import { PLANS as TENANCY_PLANS } from './tenancy';

const full = {
  plan: 'GROWTH', businessType: 'RETAIL', businessName: 'Test Shop', businessPhone: '90000 00000',
  address: { line1: '1 Test Road', area: 'Test Nagar', landmark: '', city: 'Test City', pin: '600001' },
  businessState: 'Kerala',
};

describe('setup steps', () => {
  it('has the six drawn steps in order', () => {
    expect(SETUP_STEPS).toEqual(['Plan', 'Type', 'Name', 'Phone', 'Address', 'State']);
  });

  it('needs each field, trimmed, before Continue', () => {
    expect(canContinue(3, { ...full, businessName: '   ' })).toBe(false);
    expect(canContinue(3, full)).toBe(true);
    expect(canContinue(4, { ...full, businessPhone: '' })).toBe(false);
    expect(canContinue(5, { ...full, address: { ...full.address, line1: ' \n ' } })).toBe(false);
    expect(canContinue(5, { ...full, address: { ...full.address, pin: '60001' } })).toBe(false);
    expect(canContinue(5, full)).toBe(true);
    expect(canContinue(6, { ...full, businessState: '' })).toBe(false);
    expect(canContinue(1, full)).toBe(true);
    expect(canContinue(2, full)).toBe(true);
    expect(canContinue(7, full)).toBe(false);
  });

  it('creates only with every field present, as the old form did', () => {
    expect(canCreate(full)).toBe(true);
    for (const k of ['businessName', 'businessPhone', 'businessState']) {
      expect(canCreate({ ...full, [k]: '' })).toBe(false);
    }
    expect(canCreate({ ...full, address: EMPTY_ADDRESS })).toBe(false);
    expect(canCreate({ ...full, address: undefined })).toBe(false);
    expect(canCreate({ ...full, businessName: '  ' })).toBe(false);
  });
});

describe('state search', () => {
  const list = [{ name: 'Kerala', code: '32' }, { name: 'Karnataka', code: '29' }, { name: 'Tamil Nadu', code: '33' }];
  it('matches by part of the name, any case', () => {
    expect(filterStates('kar', list).map((s) => s.name)).toEqual(['Karnataka']);
    expect(filterStates('  TAMIL   nadu ', list).map((s) => s.name)).toEqual(['Tamil Nadu']);
  });
  it('matches the GST code too, and returns all for an empty query', () => {
    expect(filterStates('32', list).map((s) => s.name)).toEqual(['Kerala']);
    expect(filterStates('', list)).toHaveLength(3);
  });
  it('searches the real list by default', () => {
    expect(filterStates('kerala').map((s) => s.code)).toEqual(['32']);
  });
});

describe('plan cards', () => {
  it('offer the four plans at the prices tenancy.js charges', () => {
    expect(SETUP_PLANS.map((p) => p.id)).toEqual(['FREE', 'GROWTH', 'PRO', 'ENTERPRISE']);
    for (const p of SETUP_PLANS) {
      expect(TENANCY_PLANS[p.id].price.replace('/yr', '')).toBe(p.price);
    }
  });
  it('bill and seat numbers come from tenancy.js PLANS (Growth 300 bills, 1 user; Pro unlimited, 3 users)', () => {
    const all = (id) => JSON.stringify(SETUP_PLANS.find((p) => p.id === id));
    expect(all('GROWTH')).toContain('300 bills a month');
    expect(all('GROWTH')).toContain('"1 user"');
    expect(all('PRO')).toContain('Unlimited bills, 3 users');
    expect(all('ENTERPRISE')).toContain('Unlimited users');
    for (const p of SETUP_PLANS.filter((x) => x.id !== 'ENTERPRISE')) { // Enterprise says "All Pro features"
      const t = TENANCY_PLANS[p.id];
      expect(JSON.stringify(p)).toContain(t.maxInvoices < 0 ? 'Unlimited bills' : `${t.maxInvoices.toLocaleString('en-IN')} bills a month`);
    }
    expect(welcomeIncludes('PRO').items).toContain('Unlimited bills');
  });
  it('names a plan, old STARTER rows aside', () => {
    expect(planLabel('growth')).toBe('Growth');
    expect(planLabel('nonsense')).toBe('Free');
  });
});

describe('welcome card', () => {
  it('lists the plan the shop is on, STARTER read as Growth', () => {
    expect(welcomeIncludes('GROWTH').items).toContain('300 bills a month');
    expect(welcomeIncludes('STARTER')).toBe(welcomeIncludes('GROWTH'));
    expect(welcomeIncludes('ENTERPRISE').more).toBeNull();
    expect(welcomeIncludes(undefined)).toBe(welcomeIncludes('FREE'));
  });
});

describe('first-day checklist', () => {
  it('has the four tasks, each opening an existing page', () => {
    expect(ONBOARD_STEPS.map((s) => s.path)).toEqual(['/settings', '/inventory', '/clients', '/sales']);
  });
  it('marks rows done, now, skipped or next', () => {
    const done = new Set(['profile']);
    expect(rowState(0, 2, done, 'profile')).toBe('done');
    expect(rowState(1, 2, done, 'product')).toBe('skipped');
    expect(rowState(2, 2, done, 'client')).toBe('now');
    expect(rowState(3, 2, done, 'sale')).toBe('next');
  });
});

describe('address step', () => {
  const a = { line1: '14, 2nd Cross', area: 'Jayanagar', landmark: 'Near the bus stop', city: 'Bengaluru', pin: '560041' };

  it('joins the five parts in a fixed order on one line', () => {
    expect(joinAddress(a)).toBe('14, 2nd Cross, Jayanagar, Near the bus stop, Bengaluru - 560041');
  });

  it('leaves out an empty landmark without a doubled comma', () => {
    expect(joinAddress({ ...a, landmark: '   ' })).toBe('14, 2nd Cross, Jayanagar, Bengaluru - 560041');
  });

  it('tidies spaces, newlines and stray commas at the ends of a part', () => {
    expect(joinAddress({ ...a, line1: '  14,  2nd\nCross, ', area: ',Jayanagar ,', landmark: '' }))
      .toBe('14, 2nd Cross, Jayanagar, Bengaluru - 560041');
  });

  it('joins nothing to an empty string', () => {
    expect(joinAddress(EMPTY_ADDRESS)).toBe('');
    expect(joinAddress()).toBe('');
  });

  it('accepts a full address, landmark or not', () => {
    expect(addressErrors(a)).toEqual({});
    expect(addressOk({ ...a, landmark: '' })).toBe(true);
  });

  it('needs the street, area and city, with a plain message for each', () => {
    const e = addressErrors({ ...EMPTY_ADDRESS, pin: '560041' });
    expect(e).toEqual({
      line1: 'Enter the building or shop number and street.',
      area: 'Enter the area or locality.',
      city: 'Enter the city.',
    });
    expect(addressErrors({ ...a, city: ' \n ' }).city).toBe('Enter the city.');
  });

  it('needs a PIN of exactly six digits, numbers only', () => {
    expect(addressErrors({ ...a, pin: '' }).pin).toBe('Enter the 6-digit PIN code.');
    expect(addressErrors({ ...a, pin: '56004' }).pin).toBe('PIN code must be 6 digits. This one has 5.');
    expect(addressErrors({ ...a, pin: '5600411' }).pin).toBe('PIN code must be 6 digits. This one has 7.');
    expect(addressErrors({ ...a, pin: '56004A' }).pin).toBe('PIN code can have numbers only.');
    expect(addressErrors({ ...a, pin: '560 041' }).pin).toBe('PIN code can have numbers only.');
    expect(addressErrors({ ...a, pin: '-56004' }).pin).toBe('PIN code can have numbers only.');
    expect(addressErrors({ ...a, pin: '５６００４１' }).pin).toBe('PIN code can have numbers only.');
    expect(addressErrors({ ...a, pin: ' 560041 ' })).toEqual({});
  });

  it('refuses an address longer than the server keeps, instead of cutting it', () => {
    const long = { ...a, line1: 'x'.repeat(ADDRESS_MAX) };
    expect(addressOk(long)).toBe(false);
    expect(addressErrors(long).line1).toMatch(/too long/);
  });

  it('does not change the parts it is given', () => {
    const copy = { ...a, line1: ' 14 ' };
    joinAddress(copy); addressErrors(copy);
    expect(copy.line1).toBe(' 14 ');
  });
});

describe('plan cards name only shipped features', () => {
  it('no plan card or welcome list offers API access or white label', async () => {
    const m = await import('./setupFlow.js');
    const all = JSON.stringify([m.SETUP_PLANS, ['FREE', 'GROWTH', 'PRO', 'ENTERPRISE'].map((p) => m.welcomeIncludes(p))]);
    expect(all).not.toMatch(/\bAPI\b|white label/i);
  });
  it('no plan card or welcome list sells "User management" (Users is on every plan; seats follow maxUsers)', async () => {
    const m = await import('./setupFlow.js');
    const all = JSON.stringify([m.SETUP_PLANS, ['FREE', 'GROWTH', 'PRO', 'ENTERPRISE'].map((p) => m.welcomeIncludes(p))]);
    expect(all).not.toMatch(/user management/i);
    expect(all).toContain('Unlimited users');
  });

describe('billsLine formats the number', () => {
  it('1000 reads 1,000 (en-IN)', () => {
    const saved = TENANCY_PLANS.GROWTH.maxInvoices;
    TENANCY_PLANS.GROWTH.maxInvoices = 100000;
    try { expect(billsLine('GROWTH')).toBe('1,00,000 bills a month'); } finally { TENANCY_PLANS.GROWTH.maxInvoices = saved; }
    TENANCY_PLANS.GROWTH.maxInvoices = 1000;
    try { expect(billsLine('GROWTH')).toBe('1,000 bills a month'); } finally { TENANCY_PLANS.GROWTH.maxInvoices = saved; }
  });
});
});
