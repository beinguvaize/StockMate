import { describe, it, expect, afterEach } from 'vitest';
import { formatCurrency, setAppTZ } from './utils';
import { formatCurrency as reportCurrency } from '../utils/financialCalculations';

// One rule: money digits are grouped by the shop's locale, never the browser's.
describe('money digit grouping follows the shop', () => {
  afterEach(() => setAppTZ({ locale: 'en-IN' }));

  it('an Indian shop gets lakh grouping on every screen, whatever the browser', () => {
    setAppTZ({ country: 'IN' });
    expect(formatCurrency(1234567.5)).toBe('₹12,34,567.50');
    expect(reportCurrency(1234567.5)).toBe('₹12,34,567.50');
  });

  it('a UAE shop gets western grouping', () => {
    setAppTZ({ country: 'AE' });
    expect(formatCurrency(1234567.5, 'AED ')).toBe('AED 1,234,567.50');
    expect(reportCurrency(1234567.5, 'AED ')).toBe('AED 1,234,567.50');
  });

  it('still never prints -0.00', () => {
    expect(formatCurrency(-0.0000001)).toBe('₹0.00');
  });

  it('a shop with no country opened after a UAE shop gets the default again, not en-AE', async () => {
    const { getAppLocale, getAppTimezone } = await import('./utils');
    setAppTZ({ country: 'AE' });
    expect(getAppLocale()).toBe('en-AE');
    expect(getAppTimezone()).toBe('Asia/Dubai');
    setAppTZ({ country: null, locale: null, timezone: null });
    expect(getAppLocale()).toBe('en-IN');
    expect(getAppTimezone()).toBe('Asia/Kolkata');
    expect(formatCurrency(1234567.5)).toBe('₹12,34,567.50');
    setAppTZ({ country: 'AE' });
    setAppTZ({});
    expect(getAppLocale()).toBe('en-IN');
  });

  it('a shop that names only its timezone keeps it, with the default locale', async () => {
    const { getAppLocale, getAppTimezone } = await import('./utils');
    setAppTZ({ country: 'AE' });
    setAppTZ({ timezone: 'Asia/Kolkata' });
    expect(getAppTimezone()).toBe('Asia/Kolkata');
    expect(getAppLocale()).toBe('en-IN');
  });

  it('TenantContext resets the locale when a shop has no profile, and on sign-out of a shop', async () => {
    const { readFileSync } = await import('node:fs');
    const src = readFileSync(new URL('../context/TenantContext.jsx', import.meta.url), 'utf8');
    expect(src).toMatch(/if \(!profile\) \{ setAppTZ\(\{\}\); return; \}/);
    expect(src.match(/applyTZFromProfile\(null\)/g)).toHaveLength(4);
  });
});
