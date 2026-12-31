import React from 'react';
import { describe, it, expect, vi } from 'vitest';
import { renderToStaticMarkup } from 'react-dom/server';
import { formatCurrency } from '../../../../lib/utils';

vi.mock('../../../../lib/supabase', () => ({ restInsert: vi.fn(), supabase: {} }));
vi.mock('../../../../context/NotificationContext', () => ({ useNotifications: () => ({ addNotification: vi.fn() }) }));
const { default: ClientPicker } = await import('./ClientPicker');

/**
 * The bill step's "After this bill" strip, editing a saved bill: the same
 * rule as the payment step (lib/editBillAccount), so the bill is counted once.
 */
const C1 = { id: 'c1', name: 'Ramesh Provisions', outstanding_balance: 10000 };
const C2 = { id: 'c2', name: 'Other Client', outstanding_balance: 2000 };
const strip = ({ client = C1, billTotal, editBill = null }) => renderToStaticMarkup(
  <ClientPicker clients={[client, ...[C1, C2].filter((c) => c.id !== client.id)]} selectedId={client.id} onSelect={() => {}} open={false} onOpenChange={() => {}}
    inputRef={null} currentTenantId="t1" billTotal={billTotal} editBill={editBill} />,
).replace(/<[^>]+>/g, '|');
const f = formatCurrency;

describe('bill-step strip when editing a bill', () => {
  it('credit bill 3,000 unpaid raised to 3,500: without this bill 7,000, after 10,500', () => {
    const t = strip({ billTotal: 3500, editBill: { clientId: 'c1', total: 3000, paid: 0 } });
    expect(t).toContain('without this bill');
    expect(t).toContain(f(7000));
    expect(t).toContain(f(10500));
    expect(t).not.toContain(f(13500));
  });
  it('part-paid 3,000 / 1,000 lowered to 2,500: 8,000 then 9,500', () => {
    const t = strip({ billTotal: 2500, editBill: { clientId: 'c1', total: 3000, paid: 1000 } });
    expect(t).toContain(f(8000));
    expect(t).toContain(f(9500));
  });
  it('fully paid bill unchanged: after is the balance (no double count)', () => {
    const t = strip({ client: { ...C1, outstanding_balance: 5000 }, billTotal: 3000, editBill: { clientId: 'c1', total: 3000, paid: 3000 } });
    expect(t).toContain(f(5000));
    expect(t).not.toContain(f(8000));
  });
  it('the bill was another client\'s: the selected client\'s balance plus what the bill leaves unpaid', () => {
    const t = strip({ client: C2, billTotal: 3000, editBill: { clientId: 'c1', total: 3000, paid: 1000 } });
    expect(t).not.toContain('without this bill');
    expect(t).toContain(f(2000));
    expect(t).toContain(f(4000));
  });
  it('a new bill reads as before: balance + bill', () => {
    const t = strip({ billTotal: 3000 });
    expect(t).not.toContain('without this bill');
    expect(t).toContain(f(13000));
  });
});
