import { describe, it, expect } from 'vitest';
import { isMissingFunction } from './useManufacturing';

describe('isMissingFunction (set_production_order_qty feature detection)', () => {
  it('treats PostgREST PGRST202 as "not deployed yet"', () => {
    expect(isMissingFunction({ code: 'PGRST202', message: 'x' })).toBe(true);
    expect(isMissingFunction({ message: 'Could not find the function public.set_production_order_qty(p_order_id, p_qty, p_tenant_id) in the schema cache' })).toBe(true);
  });
  it('does not swallow real refusals', () => {
    expect(isMissingFunction({ code: 'P0001', message: 'Access denied' })).toBe(false);
    expect(isMissingFunction(null)).toBe(false);
  });
});
