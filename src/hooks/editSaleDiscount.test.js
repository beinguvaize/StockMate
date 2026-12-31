import { describe, it, expect } from 'vitest';
import { readFileSync, existsSync } from 'fs';
import { join } from 'path';
import { EDIT_UNCONFIRMED, editFailureMessage } from '../pages/sales/lib/saleSaveOutcome';

/**
 * An edited sale's discount is saved in the same server call as the edit.
 * ==========================================================================
 *
 * editSale saved through edit_sale, then sent a second UPDATE sales SET
 * discount. Online, that second write's failure was only logged and the
 * screen said the edit saved; queued, it was a second op that could fail on
 * its own after the edit went through. edit_sale now takes p_discount
 * (20270179) and stores it in the UPDATE it already makes, so the second
 * write is gone from both paths.
 *
 * Read from the source: rendering useSales needs the whole app shell, and the
 * point here is that no second discount write exists to fail.
 * The server side is proven on DEV by
 * supabase/tests/unvoid_status_edit_discount_test.sql (b1-b4).
 */

const SRC = readFileSync(join(process.cwd(), 'src', 'hooks', 'useSales.js'), 'utf8');
const editSale = (() => {
  const a = SRC.indexOf('editSale: async');
  const b = SRC.indexOf('deleteSale: remove', a);
  expect(a).toBeGreaterThan(-1);
  expect(b).toBeGreaterThan(a);
  return SRC.slice(a, b);
})();

describe('editSale saves the discount with the edit', () => {
  it('sends the discount to edit_sale (0 clears an old one)', () => {
    expect(editSale).toMatch(/p_discount:\s*Number\(sale\.discount\)\s*\|\|\s*0/);
  });

  it('writes no separate discount update, queued or online', () => {
    expect(editSale).not.toMatch(/restUpdate\(\s*'sales'/);
    expect(editSale).not.toMatch(/table:\s*'sales',\s*type:\s*'update'/);
    expect(editSale).not.toMatch(/discount persist/);
  });

  it('queues the edit as one op', () => {
    expect(editSale).toMatch(/queueFirst\(\[\s*\{ table: 'edit_sale', type: 'rpc', payload: editParams \},?\s*\]/);
  });

  it('an online failure it cannot confirm is reported as unconfirmed, never swallowed', () => {
    expect(editSale).toMatch(/isOfflineError\(error\)/);
    expect(editSale).toMatch(/unconfirmed: true/);
  });

  it('edit_sale takes p_discount with a default, one signature (server contract)', () => {
    const f = join(process.cwd(), 'supabase', 'migrations', '20270179_unvoid_restores_invoice_status_edit_sale_discount.sql');
    expect(existsSync(f)).toBe(true);
    const sql = readFileSync(f, 'utf8');
    expect(sql).toMatch(/p_discount numeric DEFAULT NULL::numeric\)/);
    expect(sql).toMatch(/discount = COALESCE\(p_discount, discount\)/);
    expect(sql).toMatch(/EXECUTE 'DROP FUNCTION ' \|\| v_old/);
    expect(sql).toMatch(/edit_sale must have exactly one signature/);
  });
});

describe('what the screen says when an edit fails', () => {
  it('a dropped connection: may have been saved, never "Not saved", with the reason', () => {
    const msg = editFailureMessage({ error: new Error('Failed to fetch'), unconfirmed: true });
    expect(msg.startsWith(EDIT_UNCONFIRMED)).toBe(true);
    expect(msg).toMatch(/may have been saved/);
    expect(msg).toMatch(/Failed to fetch/);
    expect(msg).not.toMatch(/not saved/i);
  });

  it('a server refusal: its own words', () => {
    expect(editFailureMessage({ error: new Error('Cannot edit a sale that has returns.') }))
      .toBe('Update failed: Cannot edit a sale that has returns.');
  });

  it('no error: nothing to say', () => {
    expect(editFailureMessage({ success: true })).toBe(null);
  });
});
