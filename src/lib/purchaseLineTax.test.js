import { describe, it, expect } from 'vitest';
import { computePurchaseLineTax, purchaseTaxParams, shopStateCode, productRate, lineRate, taxColumnsFromProbe, purchaseTaxColumns } from './purchaseLineTax';

// Made-up GSTINs. 32 = Kerala, 33 = Tamil Nadu.
const KERALA_SUPPLIER = '32AAAAA0000A1Z5';
const TN_SUPPLIER = '33BBBBB1111B1Z6';
const shop = (over = {}) => ({ gst_no: '32CCCCC2222C1Z7', state: 'Kerala', tax_mode: 'INCLUSIVE', ...over });

describe('purchase line tax', () => {
  it('intra-state, inclusive: CGST and SGST are halves taken out of the amount', () => {
    const t = computePurchaseLineTax({ amount: 1180, rate: 18, business: shop(), supplierGstin: KERALA_SUPPLIER });
    expect(t).toMatchObject({ recorded: true, interstate: false, taxable: 1000, cgst: 90, sgst: 90, igst: 0, tax: 180, taxOnTop: 0, billTotal: 1180, itcEligible: true, placeOfSupply: '32' });
  });

  it('inter-state: IGST only', () => {
    const t = computePurchaseLineTax({ amount: 1050, rate: 5, business: shop(), supplierGstin: TN_SUPPLIER });
    expect(t).toMatchObject({ interstate: true, taxable: 1000, cgst: 0, sgst: 0, igst: 50, tax: 50 });
  });

  it('exclusive: the amount is before GST and the GST sits on top, the amount itself unchanged', () => {
    const t = computePurchaseLineTax({ amount: 1000, rate: 18, business: shop({ tax_mode: 'EXCLUSIVE' }), supplierGstin: KERALA_SUPPLIER });
    expect(t).toMatchObject({ inclusive: false, taxable: 1000, cgst: 90, sgst: 90, tax: 180, taxOnTop: 180, billTotal: 1180 });
  });

  it('NONE mode reads the typed amount as the supplier\'s final figure', () => {
    const t = computePurchaseLineTax({ amount: 112, rate: 12, business: shop({ tax_mode: 'NONE', gst_registration_type: 'REGULAR' }), supplierGstin: KERALA_SUPPLIER });
    expect(t).toMatchObject({ inclusive: true, taxable: 100, tax: 12 });
  });

  it('halves always add back to the whole, the odd paisa going to SGST', () => {
    const t = computePurchaseLineTax({ amount: 100.01, rate: 5, business: shop(), supplierGstin: KERALA_SUPPLIER });
    expect(Math.round((t.cgst + t.sgst) * 100)).toBe(Math.round(t.tax * 100));
    expect(Math.round((t.taxable + t.tax) * 100)).toBe(10001);
  });

  it('composition shop: tax recorded, no ITC', () => {
    const t = computePurchaseLineTax({ amount: 1180, rate: 18, business: shop({ gst_registration_type: 'COMPOSITION' }), supplierGstin: KERALA_SUPPLIER });
    expect(t).toMatchObject({ recorded: true, tax: 180, itcEligible: false });
  });

  it('unregistered shop: no ITC', () => {
    const t = computePurchaseLineTax({ amount: 1180, rate: 18, business: shop({ gst_no: '', gst_registration_type: 'UNREGISTERED' }), supplierGstin: KERALA_SUPPLIER });
    expect(t.itcEligible).toBe(false);
  });

  it('supplier with no GSTIN: tax recorded, no ITC, no GSTIN saved', () => {
    const t = computePurchaseLineTax({ amount: 1180, rate: 18, business: shop(), supplierGstin: '' });
    expect(t).toMatchObject({ recorded: true, tax: 180, itcEligible: false, supplierGstin: null, interstate: false });
  });

  it('no rate: nothing recorded, nothing assumed, and no parameters sent', () => {
    const t = computePurchaseLineTax({ amount: 590, rate: '', business: shop(), supplierGstin: KERALA_SUPPLIER });
    expect(t).toMatchObject({ recorded: false, tax: 0, taxable: 590, itcEligible: false });
    expect(purchaseTaxParams(t)).toEqual({});
  });

  it('0% is a real rate', () => {
    const t = computePurchaseLineTax({ amount: 500, rate: 0, business: shop(), supplierGstin: KERALA_SUPPLIER });
    expect(t).toMatchObject({ recorded: true, taxRate: 0, tax: 0, taxable: 500 });
  });

  it('parameters carry every saved field', () => {
    const t = computePurchaseLineTax({ amount: 1180, rate: 18, business: shop(), supplierGstin: KERALA_SUPPLIER.toLowerCase() });
    expect(purchaseTaxParams(t)).toEqual({
      p_taxable_amount: 1000, p_tax_rate: 18, p_cgst_amount: 90, p_sgst_amount: 90, p_igst_amount: 0,
      p_itc_eligible: true, p_supplier_gstin: KERALA_SUPPLIER, p_place_of_supply: '32',
    });
  });

  it('shop state: explicit code, then GSTIN, then the state name', () => {
    expect(shopStateCode({ state_code: '29', gst_no: KERALA_SUPPLIER })).toBe('29');
    expect(shopStateCode({ gst_no: TN_SUPPLIER })).toBe('33');
    expect(shopStateCode({ state: 'Kerala' })).toBe('32');
    expect(shopStateCode({})).toBe('');
  });

  it('unknown shop state counts as intra-state', () => {
    const t = computePurchaseLineTax({ amount: 1180, rate: 18, business: { tax_mode: 'INCLUSIVE', gst_registration_type: 'REGULAR' }, supplierGstin: TN_SUPPLIER });
    expect(t.interstate).toBe(false);
  });

  it('product rate comes from taxRate only, never the tax_rate column default of 18', () => {
    expect(productRate({ taxRate: 12, tax_rate: 18 })).toBe(12);
    expect(productRate({ tax_rate: 18 })).toBeNull();
    expect(lineRate('abc')).toBeNull();
    expect(lineRate(150)).toBeNull();
  });

  it('the column probe: yes, no, or cannot tell', () => {
    expect(taxColumnsFromProbe(null)).toBe(true);
    expect(taxColumnsFromProbe({ code: '42703', message: 'column purchases.tax_rate does not exist' })).toBe(false);
    expect(taxColumnsFromProbe({ code: 'PGRST204' })).toBe(false);
    expect(taxColumnsFromProbe({ message: 'Failed to fetch' })).toBeNull();
  });

  it('offline cache row carries the same columns the server writes', () => {
    expect(purchaseTaxColumns({})).toEqual({});
    expect(purchaseTaxColumns({ p_tax_rate: 5, p_taxable_amount: 100, p_cgst_amount: 2.5, p_sgst_amount: 2.5, p_igst_amount: 0, p_itc_eligible: true, p_supplier_gstin: null, p_place_of_supply: '32' }))
      .toMatchObject({ tax_rate: 5, taxable_amount: 100, cgst_amount: 2.5, place_of_supply: '32' });
  });
});
