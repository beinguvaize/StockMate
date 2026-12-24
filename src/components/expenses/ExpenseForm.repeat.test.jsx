import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../test/miniDom.js';

/**
 * A new expense with Repeat on, whose save answer was lost. "Check again"
 * finding the expense must also set up the repeat, exactly once: the
 * template id is made from the expense id, so a second try (or a template
 * that did land) never makes a second template.
 */
const state = {};
vi.mock('../../lib/supabase', () => ({ supabase: {
  from: (t) => ({ select: () => ({ eq: (_c, v) => ({ maybeSingle: async () => state.lookup(t, v) }) }) }),
} }));
vi.mock('../ui/Dialog', () => ({ default: ({ open, children }) => (open ? <div>{children}</div> : null) }));

globalThis.React = React;
const { default: ExpenseForm } = await import('./ExpenseForm.jsx');
const { todayISOInAppTZ } = await import('../../lib/utils');

let dom; let root; let act;
const walk = (n, pred, out = []) => { if (pred(n)) out.push(n); for (const c of n.childNodes || []) walk(c, pred, out); return out; };
const find = (pred) => walk(dom.container, pred)[0];
const text = () => dom.container.textContent;
const props = (el) => el[Object.keys(el).find((k) => k.startsWith('__reactProps$'))];
const ev = { preventDefault() {}, stopPropagation() {} };
const submit = async () => act(async () => { await props(find((n) => n.nodeName === 'FORM')).onSubmit(ev); });
const button = (t) => find((n) => n.nodeName === 'BUTTON' && n.textContent.trim() === t);
const click = async (el) => act(async () => { await props(el).onClick(ev); });

const initial = () => ({
  date: todayISOInAppTZ(), amount: '340', category: 'Tea and snacks', note: 'Tea', payment_method: 'CASH',
  gst_claimable: false, gst_rate: '', vendor_gstin: '', exclude_from_pl: false, location_id: '',
  repeat: 'DAILY', weekdays: [1, 2, 3, 4, 5, 6, 7],
});

const mount = async () => {
  const { createRoot } = await import('react-dom/client');
  root = createRoot(dom.container);
  const init = initial();
  await act(async () => {
    root.render(<ExpenseForm open initial={init} onClose={state.onClose} onSaved={state.onSaved} refetch={state.refetch}
      categories={['Tea and snacks']} addExpense={state.addExpense} updateExpense={vi.fn()}
      addRecurringTemplate={state.addTemplate} addExpenseCategory={vi.fn()} />);
  });
};

beforeEach(async () => {
  dom = installMiniDom();
  ({ act } = await import('react'));
  state.onClose = vi.fn(); state.onSaved = vi.fn(); state.refetch = vi.fn(async () => {});
  state.addExpense = vi.fn(async () => ({ error: { message: '', status: 504 } }));
  state.addTemplate = vi.fn(async () => ({ error: null }));
  state.lookup = vi.fn(async (_t, v) => ({ data: { id: v }, error: null }));
  vi.spyOn(console, 'error').mockImplementation(() => {});
});
afterEach(async () => {
  await act(async () => root?.unmount());
  root = null;
  dom.cleanup();
  vi.restoreAllMocks();
});

describe('Expense with a repeat, after an unclear save', () => {
  it('Check again -> found sets up the repeat once, with an id from the expense id', async () => {
    await mount();
    await submit();
    expect(state.addTemplate).not.toHaveBeenCalled();
    await click(button('Check again'));
    const expenseId = state.addExpense.mock.calls[0][0].id;
    expect(state.lookup).toHaveBeenCalledWith('expenses', expenseId);
    expect(state.addTemplate).toHaveBeenCalledTimes(1);
    expect(state.addTemplate.mock.calls[0][0]).toMatchObject({ id: `RET-${expenseId}`, amount: 340, note: 'Tea', frequency: 'DAILY' });
    expect(state.onClose).toHaveBeenCalledTimes(1);
  });

  it('the template already there (its id taken, read back) counts as set up', async () => {
    state.addTemplate = vi.fn(async () => ({ error: { code: '23505', message: 'duplicate key value violates unique constraint "recurring_expense_templates_pkey"' } }));
    await mount();
    await submit();
    await click(button('Check again'));
    const expenseId = state.addExpense.mock.calls[0][0].id;
    expect(state.lookup).toHaveBeenLastCalledWith('recurring_expense_templates', `RET-${expenseId}`);
    expect(state.onClose).toHaveBeenCalledTimes(1);
  });

  it('repeat failing after Check again: says the expense is saved, the repeat is not; Save retries the repeat only', async () => {
    state.addTemplate = vi.fn()
      .mockResolvedValueOnce({ error: { code: '42501', message: 'permission denied' } })
      .mockResolvedValueOnce({ error: null });
    await mount();
    await submit();
    await click(button('Check again'));
    expect(state.onClose).not.toHaveBeenCalled();
    expect(text()).toContain('Expense saved, but the repeat could not be set up');
    // Save again: same expense id comes back a duplicate, is read back as
    // saved, and only the repeat is tried again, with the same template id.
    state.addExpense.mockImplementation(async () => ({ error: { code: '23505', message: 'duplicate key value violates unique constraint "expenses_pkey"' } }));
    await submit();
    expect(state.addExpense.mock.calls[1][0].id).toBe(state.addExpense.mock.calls[0][0].id);
    const ids = state.addTemplate.mock.calls.map((c) => c[0].id);
    expect(ids).toHaveLength(2);
    expect(ids[1]).toBe(ids[0]);
    expect(state.onSaved).toHaveBeenCalledTimes(1);
  });

  it('a clean save with Repeat makes the template from the expense id too', async () => {
    state.addExpense = vi.fn(async () => ({ error: null }));
    await mount();
    await submit();
    const expenseId = state.addExpense.mock.calls[0][0].id;
    expect(state.addTemplate.mock.calls[0][0].id).toBe(`RET-${expenseId}`);
    expect(state.onSaved).toHaveBeenCalledTimes(1);
  });

  it('Check again -> not found: no template, form kept', async () => {
    state.lookup = vi.fn(async () => ({ data: null, error: null }));
    await mount();
    await submit();
    await click(button('Check again'));
    expect(state.addTemplate).not.toHaveBeenCalled();
    expect(text()).toContain('It did not save');
  });
});
