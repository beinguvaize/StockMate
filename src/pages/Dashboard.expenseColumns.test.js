// The Dashboard's expenses reads name their columns. The fake server in the
// other Dashboard tests answers whatever is asked, so a column that does not
// exist in the real `expenses` table went unnoticed and every expenses read on
// the web Dashboard failed with "Could not load". This pins the list to
// columns the table has.
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { describe, it, expect } from 'vitest';

const EXPENSES_TABLE_COLUMNS = new Set([
  'id', 'category', 'amount', 'note', 'date', 'route_id', 'created_at', 'split_type',
  'is_seed', 'tenant_id', 'updated_at', 'deleted_at', 'payment_method', 'gst_rate',
  'gst_amount', 'vendor_gstin', 'recurring_template_id', 'location_id',
  'exclude_from_pl', 'payroll_id',
]);

describe('Dashboard expenses read', () => {
  const source = readFileSync(fileURLToPath(new URL('./Dashboard.jsx', import.meta.url)), 'utf8');
  const match = source.match(/const EXPENSE_COLS = '([^']+)'/);

  it('declares its column list', () => {
    expect(match).not.toBeNull();
  });

  it('asks only for columns the expenses table has', () => {
    const asked = match[1].split(',').map((c) => c.trim());
    const unknown = asked.filter((c) => !EXPENSES_TABLE_COLUMNS.has(c));
    expect(unknown).toEqual([]);
  });

  it('reads the note, which is what an expense was for', () => {
    expect(match[1].split(',').map((c) => c.trim())).toContain('note');
  });
});
