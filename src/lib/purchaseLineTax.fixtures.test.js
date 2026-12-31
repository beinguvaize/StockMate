import { describe, it, expect } from 'vitest';
import fx from '../../shared/fixtures/purchase_line_tax.json';
import { computePurchaseLineTax } from './purchaseLineTax';

// Every case lives in shared/fixtures/purchase_line_tax.json. The phone's
// suite (mobile_app/test/purchase_line_tax_contract_test.dart) runs the same
// file against the Dart port. Add a case to the JSON, not to this file.

describe('purchase line tax: shared fixtures', () => {
  it('has cases', () => {
    expect(fx.cases.length).toBeGreaterThanOrEqual(15);
  });
  for (const c of fx.cases) {
    it(c.why, () => {
      const { amount, rate, inclusive, business, supplierGstin } = c.input;
      const t = computePurchaseLineTax({
        amount, rate, supplierGstin,
        business: { ...business, tax_mode: inclusive ? 'INCLUSIVE' : 'EXCLUSIVE' },
      });
      for (const [k, v] of Object.entries(c.expect)) {
        expect(t[k], k).toEqual(v);
      }
    });
  }
});
