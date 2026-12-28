import React from 'react';
import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { installMiniDom } from '../../../test/miniDom.js';

/**
 * The server works out what a return is worth. When that is not the figure the
 * form showed and sent (an old tab), the page says so, for credit and for money
 * back. The real hook, on a played server.
 */
const srv = vi.hoisted(() => ({ value: 900, refund: null, fails: false, hangs: false, bill: null, asks: 0, checked: null }));
vi.mock('../../../lib/supabase', () => ({ supabase: {}, restRpc: vi.fn() }));
vi.mock('../../../lib/clientRefundApi', async (real) => ({
  ...(await real()),
  readCanRefund: async () => true,
  readReturnBill: async ({ saleId }) => { await srv.bill; return { way: 'INCLUSIVE', paid: 10, back: new Map(), returned: 0, asked: saleId, n: srv.asks += 1 }; },
  readReturnRefunds: async () => ({ rows: [] }),
  readRefundOfReturn: async () => (srv.hangs ? new Promise(() => {}) : { refund: srv.refund }),
  readReturnValue: async () => (srv.hangs ? new Promise(() => {}) : srv.fails ? { error: new Error('no answer') } : { value: srv.value }),
}));
vi.mock('../../../lib/rustcore/probe', () => ({ runReturnCheck: (...given) => { srv.checked = given; } }));
globalThis.React = React;

let dom; let root; let act; let notes; let errors;
const seen = {};
beforeEach(async () => {
  dom = installMiniDom();
  ({ act } = React);
  globalThis.IS_REACT_ACT_ENVIRONMENT = true;
  const { createRoot } = await import('react-dom/client');
  const { default: useReturnRefunds } = await import('./useReturnRefunds');
  Object.assign(srv, { value: 900, refund: null, fails: false, hangs: false, bill: null, asks: 0 });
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

const save = async (payload, wait = true) => {
  await act(async () => seen.flow.openReturn({ id: 'S1', items: [] }));
  await act(async () => { const done = seen.flow.submit({ items: [], total_amount: 1000, date: '2026-12-25', ...payload }); if (wait) await done; });
};
const toast = () => seen.flow.overlays.props.children.find((c) => c?.props?.toast).props;
const toastText = () => JSON.stringify(seen.flow.overlays.props.children.map((c) => c?.props?.toast?.text ?? ''));

describe('a return booked at another value than the form showed', () => {
  it('kept as credit: both figures are said', async () => {
    await save({ client_id: 'C1' });
    expect(notes).toEqual([['success', 'Return processed, stock restored.'], ['info', 'The return was booked at ₹900, not the ₹1,000 on the form.']]);
  });
  it('money back: the slip has the server\'s amount, and both figures are said', async () => {
    srv.refund = { id: 'RFD-1', amount: 900, method: 'CASH' };
    await save({ refund_method: 'CASH' });
    expect(toastText()).toContain('₹900 in cash');
    expect(toast().toast.title).toBe('Return done.');
    expect(toast().onPrint).toBeTypeOf('function');
    expect(notes).toEqual([['info', 'The return was booked at ₹900, not the ₹1,000 on the form.']]);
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
  it('the Rust core check is told the figure on the form and what the form knew of the bill', async () => {
    await save({ client_id: 'C1' });
    expect(srv.checked[0]).toBe('T1');
    expect(srv.checked[4]).toEqual({ known: expect.objectContaining({ way: 'INCLUSIVE', asked: 'S1' }), shown: 1000 });
  });
  it('until the bill is answered for, at every opening, the form is told that its figure is not sure', async () => {
    let answer;
    for (const n of [1, 2]) {
      srv.bill = new Promise((r) => { answer = r; });
      await act(async () => seen.flow.openReturn({ id: 'S1', items: [] }));
      expect(seen.flow.formProps.known).toMatchObject({ way: null, unsure: 'asking' });
      await act(async () => answer());
      expect(seen.flow.formProps.known).toMatchObject({ way: 'INCLUSIVE', n });
      expect(seen.flow.formProps.known.unsure).toBeUndefined();
      await act(async () => seen.flow.openReturn(null));
    }
  });
  it('the value could not be read back: said and logged', async () => {
    srv.fails = true;
    await save({ client_id: 'C1' });
    expect(notes[0]).toEqual(['success', 'Return processed, stock restored.']);
    expect(notes[1][1]).toContain('could not be read back');
    expect(errors).toHaveBeenCalled();
  });
  it('no answer comes: said as saved at once, and after 3 seconds that the value was not read', async () => {
    srv.hangs = true;
    vi.useFakeTimers();
    try {
      await save({ client_id: 'C1' }, false);
      expect(notes).toEqual([['success', 'Return processed, stock restored.']]);
      await act(async () => { await vi.advanceTimersByTimeAsync(3100); });
      expect(notes[1][1]).toContain('could not be read back');
      await save({ refund_method: 'CASH' }, false);
      // No figure before the server's is read.
      expect(toast().toast).toMatchObject({ title: 'Return saved.', text: '' });
      expect(toast().onPrint).toBeNull();
      await act(async () => { await vi.advanceTimersByTimeAsync(3100); });
      expect(toast().toast).toMatchObject({ title: 'Return saved.', text: 'On the form: ₹1,000 in cash to the customer. The amount booked could not be read back.' });
      expect(toast().onPrint).toBeNull();
    } finally { vi.useRealTimers(); }
  });
});
