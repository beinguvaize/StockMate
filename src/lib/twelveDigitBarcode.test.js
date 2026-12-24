import JsBarcode from 'jsbarcode';
import { describe, it, expect } from 'vitest';
import { barcodeFormat, ean13CheckDigit } from './labelPrint';
import { buildCatalogIndex, resolveScan } from './pos/catalog';

/** What a scanner reads from the label: the data the bars hold. */
const scanOf = (value) => {
  const drawn = {};
  JsBarcode(drawn, value, { format: barcodeFormat(value) });
  return data(drawn);
};
// Without the white space around the bars.
const data = (d) => d.encodings.map((e) => e.data).join('').replace(/^0+|0+$/g, '');
const bars = (value, format) => { const d = {}; JsBarcode(d, value, { format }); return data(d); };

const TYPED = '123456789013'; // not a UPC-A: its last digit is not a check digit
const UPC = '012345678905';

describe('a product with a 12-digit barcode', () => {
  it('typed by hand: the label holds the same 12 digits, not a 13th', () => {
    expect(barcodeFormat(TYPED)).toBe('CODE128');
    expect(scanOf(TYPED)).toBe(bars(TYPED, 'CODE128'));
    expect(scanOf(TYPED)).not.toBe(bars(TYPED + ean13CheckDigit(TYPED), 'EAN13'));
  });

  it('a real UPC-A prints as one: the same bars as EAN-13 with a 0 in front, which the till finds', () => {
    expect(barcodeFormat(UPC)).toBe('UPC');
    expect(scanOf(UPC)).toBe(bars(`0${UPC}`, 'EAN13'));
    const index = buildCatalogIndex([{ id: 'a', barcode: UPC }]);
    expect([UPC, `0${UPC}`].map((c) => resolveScan(index, c)?.id)).toEqual(['a', 'a']);
  });

  it('13 digits are printed as before', () => {
    expect(barcodeFormat('8901234567890')).toBe('EAN13');
    expect(barcodeFormat('8901234567894')).toBe('CODE128');
  });

  it('labels already printed with the 13th digit are found', () => {
    const index = buildCatalogIndex([{ id: 'a', barcode: TYPED }, { id: 'u', barcode: UPC }]);
    expect(resolveScan(index, TYPED + ean13CheckDigit(TYPED))?.id).toBe('a');
    expect(resolveScan(index, UPC + ean13CheckDigit(UPC))?.id).toBe('u');
  });

  it('a product that carries the scanned code itself comes first; a wrong check digit finds nothing', () => {
    const full = TYPED + ean13CheckDigit(TYPED);
    const index = buildCatalogIndex([{ id: 'a', barcode: TYPED }, { id: 'b', barcode: full }]);
    expect(resolveScan(index, full).id).toBe('b');
    const bad = TYPED + ((Number(ean13CheckDigit(TYPED)) + 1) % 10);
    expect(resolveScan(buildCatalogIndex([{ id: 'a', barcode: TYPED }]), bad)).toBeNull();
  });
});
