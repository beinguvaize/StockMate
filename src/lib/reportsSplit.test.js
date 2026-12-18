// The reports split (owner 16 Dec, Director 17 Dec): Growth = basic, Pro =
// detailed. Every report carries a plan; the lists are pinned here.
import { describe, it, expect } from 'vitest';
import { REPORT_CATALOGUE, reportLock, DETAILED_FEATURE } from './reportsView';
import { PLANS, hasFeature } from './tenancy';

const GROWTH = [
  'BUSINESS', 'DAILY_SALES', 'EXPENSES', 'PURCHASES', 'CLIENTS', 'CLIENT_STATEMENT', 'AR_AGING', 'AP_AGING',
  'INVENTORY', 'LOW_STOCK', 'EXPIRY', 'UNVERIFIED_COST', 'IMEI_SERIAL', 'FINANCIALS',
  'GSTR1', 'GSTR3B', 'PURCHASE_REGISTER', 'GSTR2B_RECON',
];
const PRO = [
  'PROFITABILITY', 'BILL_PROFIT', 'PARTY_PROFIT', 'CATEGORY_PROFIT', 'ITEM_PARTY', 'PRODUCT_SALES',
  'PRODUCT_MOVEMENT', 'SALES_BY_PARTY', 'ALL_TRANSACTIONS', 'BALANCE_SHEET', 'TRIAL_BALANCE',
  'GENERAL_LEDGER', 'CASH_FLOW', 'BUDGET_ACTUAL', 'YOY',
];
const BY_MODULE = { LOGISTICS: 'vehicles', HR: 'payroll' };

describe('every report has a plan', () => {
  it('each catalogue entry names GROWTH or PRO', () => {
    for (const r of REPORT_CATALOGUE) expect(['GROWTH', 'PRO'], r.id).toContain(r.plan);
  });
  it('the Growth and Pro lists are exactly the approved ones', () => {
    const plain = REPORT_CATALOGUE.filter((r) => !r.module);
    expect(plain.filter((r) => r.plan === 'GROWTH').map((r) => r.id).sort()).toEqual([...GROWTH].sort());
    expect(plain.filter((r) => r.plan === 'PRO').map((r) => r.id).sort()).toEqual([...PRO].sort());
  });
  it('Deliveries and Staff & Payroll follow their modules', () => {
    const tied = Object.fromEntries(REPORT_CATALOGUE.filter((r) => r.module).map((r) => [r.id, r.module]));
    expect(tied).toEqual(BY_MODULE);
  });
  it('Profit & Loss is basic', () => {
    expect(REPORT_CATALOGUE.find((r) => r.id === 'FINANCIALS').plan).toBe('GROWTH');
  });
  it('35 reports, none lost', () => expect(REPORT_CATALOGUE).toHaveLength(35));
});

describe('the reports_detailed feature', () => {
  it('Pro and Enterprise have it, Growth and Free do not', () => {
    expect(hasFeature('PRO', DETAILED_FEATURE)).toBe(true);
    expect(hasFeature('ENTERPRISE', DETAILED_FEATURE)).toBe(true);
    expect(hasFeature('GROWTH', DETAILED_FEATURE)).toBe(false);
    expect(hasFeature('FREE', DETAILED_FEATURE)).toBe(false);
    expect(PLANS.STARTER.features).not.toContain(DETAILED_FEATURE);
  });
});

describe('reportLock', () => {
  const get = (id) => REPORT_CATALOGUE.find((r) => r.id === id);
  it('Growth: Pro reports locked, basic open', () => {
    expect(reportLock(get('BALANCE_SHEET'), { detailed: false })).toEqual({ plan: 'PRO' });
    expect(reportLock(get('GSTR2B_RECON'), { detailed: false })).toBeNull();
  });
  it('Pro (a trial is Pro): nothing locked', () => {
    expect(REPORT_CATALOGUE.every((r) => reportLock(r, { detailed: true, module: () => true }) === null)).toBe(true);
  });
  it('module reports ask the module gate (payroll grandfather included)', () => {
    expect(reportLock(get('HR'), { detailed: false, module: (m) => m === 'payroll' })).toBeNull();
    expect(reportLock(get('LOGISTICS'), { detailed: true, module: () => false })).toEqual({ plan: 'PRO' });
  });
});
