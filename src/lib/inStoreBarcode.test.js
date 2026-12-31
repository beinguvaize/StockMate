import { describe, it, expect, vi, afterEach } from 'vitest';
import { genInternalBarcode, isValidEan13, ean13CheckDigit } from './labelPrint';
import { parseScaleBarcode, scaleLabelOf } from './scaleBarcode';
import { buildCatalogIndex, resolveScan } from './pos/catalog';

const ean = (body) => body + ean13CheckDigit(body);

describe('an in-store barcode is not a weighed item', () => {
  afterEach(() => vi.restoreAllMocks());

  it('a new code is a valid EAN-13 that the scale setting does not read', () => {
    for (let i = 0; i < 500; i += 1) {
      const code = genInternalBarcode(new Set());
      expect(isValidEan13(code)).toBe(true);
      expect(parseScaleBarcode(code)).toBeNull();
    }
  });

  it('so is the last resort, when fifty tries were all taken', () => {
    const code = genInternalBarcode({ has: () => true });
    expect(isValidEan13(code)).toBe(true);
    expect(parseScaleBarcode(code)).toBeNull();
  });

  it('a code already printed with 21 finds its product; a real scale label still weighs', () => {
    const old = ean('211234500380');
    const index = buildCatalogIndex([{ id: 'soap', name: 'Soap', barcode: old }, { id: 'tomato', name: 'Tomato', sku: '12345' }]);
    expect(parseScaleBarcode(old)).toMatchObject({ itemCode: '12345', quantity: 0.38 }); // what the till did: 0.38 kg of tomato
    expect(scaleLabelOf(old, index.byBarcode)).toBeNull();
    expect(resolveScan(index, old).id).toBe('soap');
    expect(scaleLabelOf(ean('211234500500'), index.byBarcode)).toMatchObject({ itemCode: '12345', quantity: 0.5 });
  });
});
