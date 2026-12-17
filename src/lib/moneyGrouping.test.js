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
});
