import { describe, it, expect } from 'vitest';
import { readFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';
import { editMetaOf } from './editMeta';
import { computePosTotals } from './posTotals';

const here = dirname(fileURLToPath(import.meta.url));

describe('editing a bill loads its order discount', () => {
  it('editMetaOf carries the discount', () => {
    expect(editMetaOf({ id: 'S1', discount: 100, totalAmount: 1003.5, paidAmount: 1003.5 })).toMatchObject({ discount: 100 });
    expect(editMetaOf({ id: 'S1', discount: '40.5' }).discount).toBe(40.5);
    expect(editMetaOf({ id: 'S1' }).discount).toBe(0);
    expect(editMetaOf(null)).toBeNull();
  });
  it('the builder sets its discount field from it in edit mode', () => {
    const src = readFileSync(join(here, '..', 'components', 'InvoiceBuilder.jsx'), 'utf8');
    expect(src).toMatch(/editMeta\.discount/);
    expect(src).toMatch(/setDiscount\(d > 0 \? String\(d\) : ''\)/);
  });
  it('re-saving an unchanged discounted bill gives the same total and the flag', () => {
    const cart = [{ price: 250, quantity: 2, taxRate: 18 }, { price: 500, quantity: 1, taxRate: 5 }];
    const meta = editMetaOf({ discount: 100 });
    const t = computePosTotals(cart, { taxMode: 'EXCLUSIVE', discount: String(meta.discount) });
    expect(Math.round(t.total * 100) / 100).toBe(1003.5);
    expect(t.gstAfterDiscount).toBe(true);
    // before: the field started blank, so the re-saved bill came out at 1115
    expect(Math.round(computePosTotals(cart, { taxMode: 'EXCLUSIVE', discount: '' }).total * 100) / 100).toBe(1115);
  });
});
