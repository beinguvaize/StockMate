import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';

/**
 * The server works out what a return is worth. When that is not the figure the
 * form showed and sent (an old tab), the page says so, for credit and for money
 * back. The real hook, on a played server.
 */
const srv = vi.hoisted(() => ({ value: 900, refund: null, fails: false }));
vi.mock('../../../lib/supabase', () => ({ supabase: {}, restRpc: vi.fn() }));
vi.mock('../../../lib/clientRefundApi', async (real) => ({
  ...(await real()),
  readCanRefund: async () => true,
  readReturnBill: async ({ saleId }) => ({ way: 'INCLUSIVE', paid: 10, back: new Map(), returned: 0, asked: saleId }),
  readReturnRefunds: async () => ({ rows: [] }),
  readRefundOfReturn: async () => ({ refund: srv.refund }),
  readReturnValue: async () => (srv.fails ? { error: new Error('no answer') } : { value: srv.value }),
}));
vi.mock('../../../lib/rustcore/probe', () => ({ runReturnCheck: () => {} }));
globalThis.React = React;

let dom; let root; let act; let notes; let errors;
const seen = {};
beforeEach(async () => {
  dom = installMiniDom();
  ({ act } = React);
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  const { createRoot } = await import('react-dom/client');
  const { default: useReturnRefunds } = await import('./useReturnRefunds');
  Object.assign(srv, { value: 900, refund: null, fails: false });
  notes = [];
  errors = vi.spyOn(console, 'error').mockImplementation(() => {});
  const Page = () => {
    const flow = useReturnRefunds({
      tenantId: 'T1', userId: 'u1', isOwner: true, sales: [], clients: [], invoices: [], salesReturns: [],
      processSalesReturn: async () => ({ success: true }), addNotification: (m, type) => notes.push([type, m]), navigate: () => {},
    });
    React.useEffect(() => { seen.flow = flow; });
    return null;
  };
  root = createRoot(dom.document.createElement('div'));
  await act(async () => root.render(<Page />));
});
afterEach(async () => { await act(async () => root.unmount()); errors.mockRestore(); dom.restore?.(); });

const save = async (payload) => {
  await act(async () => seen.flow.openReturn({ id: 'S1', items: [] }));
  await act(async () => seen.flow.submit({ items: [], total_amount: 1000, date: '2026-12-25', ...payload }));
};
const toastText = () => JSON.stringify(seen.flow.overlays.props.children.map((c) => c?.props?.toast?.text ?? ''));

describe('a return booked at another value than the form showed', () => {
  it('kept as credit: both figures are said', async () => {
    await save({ client_id: 'C1' });
    expect(notes).toEqual([['info', 'Return processed, stock restored. It was booked at ₹900, not the ₹1,000 on the form.']]);
  });
  it('money back: the slip has the server\'s amount, and both figures are said', async () => {
    srv.refund = { id: 'RFD-1', amount: 900, method: 'CASH' };
    await save({ refund_method: 'CASH' });
    expect(toastText()).toContain('₹900 in cash');
    expect(toastText()).toContain('It was booked at ₹900, not the ₹1,000 on the form.');
  });
  it('the same value: nothing more is said', async () => {
    srv.value = 1000;
    await save({ client_id: 'C1' });
    expect(notes).toEqual([['success', 'Return processed, stock restored.']]);
  });
  it('the form is given what the server knows of the opened bill, and of no other', async () => {
    expect(seen.flow.formProps.known).toBeNull();
    await act(async () => seen.flow.openReturn({ id: 'S1', items: [] }));
    expect(seen.flow.formProps.known).toMatchObject({ way: 'INCLUSIVE', asked: 'S1' });
    await act(async () => seen.flow.openReturn(null));
    expect(seen.flow.formProps.known).toBeNull();
  });
  it('the value could not be read back: said and logged', async () => {
    srv.fails = true;
    await save({ client_id: 'C1' });
    expect(notes[0][1]).toContain('could not be read back');
    expect(errors).toHaveBeenCalled();
  });
});
