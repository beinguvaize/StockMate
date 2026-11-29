import { describe, it, expect } from 'vitest';
import { gatedPurchaseTaxParams, gatedLineTaxKeys, purchaseTaxParams, taxColumnsFromProbe } from './purchaseLineTax';

/**
 * Production without 20261201 has the old process_purchase. PostgREST picks a
 * function by its named parameters, so a call that carries p_tax_rate & co.
 * finds no match and the purchase is not saved. These pin that the save only
 * sends tax when the column probe says yes.
 */
const taxed = purchaseTaxParams({
  recorded: true, taxable: 100, taxRate: 18, cgst: 9, sgst: 9, igst: 0,
  itcEligible: true, supplierGstin: '32AAAAA0000A1Z5', placeOfSupply: '32',
});

describe('purchase tax gate (database without the new SQL)', () => {
  it('process_purchase gets no tax parameters when the columns are absent', () => {
    const absent = taxColumnsFromProbe({ code: '42703', message: 'column purchases.tax_rate does not exist' });
    expect(absent).toBe(false);
    expect(gatedPurchaseTaxParams(absent, taxed)).toEqual({});
  });

  it('nor before the probe answers, or when it could not tell', () => {
    expect(gatedPurchaseTaxParams(null, taxed)).toEqual({});
    expect(gatedPurchaseTaxParams(undefined, taxed)).toEqual({});
  });

  it('edit_purchase_bill lines carry no tax keys when the columns are absent', () => {
    expect(gatedLineTaxKeys(false, taxed)).toEqual({});
    expect(gatedLineTaxKeys(null, taxed)).toEqual({});
  });

  it('with the columns present the tax is sent', () => {
    expect(gatedPurchaseTaxParams(true, taxed)).toEqual(taxed);
    expect(gatedLineTaxKeys(true, taxed)).toMatchObject({ tax_rate: 18, cgst_amount: 9, taxable_amount: 100 });
  });

  it('a line with no rate sends nothing even when the columns exist', () => {
    expect(gatedPurchaseTaxParams(true, undefined)).toEqual({});
    expect(gatedLineTaxKeys(true, {})).toEqual({});
  });
});
