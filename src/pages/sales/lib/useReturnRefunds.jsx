import React, { useCallback, useEffect, useRef, useState } from 'react';
import { generateRef } from '../../../lib/utils';
import { writeSession } from '../../../lib/writeSession';
import { supabase, restRpc } from '../../../lib/supabase';
import {
  readCanRefund, readRefundLimit, readReturnRefunds, readRefundOfReturn, readReturnValue, readReturnBill, deleteClientRefund, paidBackByReturn,
} from '../../../lib/clientRefundApi';
import { refundFailure, refundToastText, returnValueNote, owingBillNames } from '../../../lib/clientRefund';
import { knownBalance } from '../../../components/clients/paymentActions';
import { returnClientOf } from '../../../lib/returnClient';
import { runReturnCheck } from '../../../lib/rustcore/probe';
import useOnline from '../../../hooks/useOnline';
import RefundRefusalDialog from '../../../components/refunds/RefundRefusalDialog';
import DeleteRefundDialog from '../../../components/refunds/DeleteRefundDialog';
import RefundSlip from '../../../components/refunds/RefundSlip';
import { RefundDoneToast } from '../../../components/refunds/RefundParts';

/** What the form is told of its bill until the server has answered. */
const ASKING = Object.freeze({ way: null, paid: null, unsure: 'asking' });

/** The answer, or { error } when it is not there after 3 seconds. */
const withinSeconds = (reading) => {
  let timer;
  const late = new Promise((r) => { timer = setTimeout(() => r({ error: new Error('no answer in 3 seconds') }), 3000); });
  return Promise.race([reading, late]).finally(() => clearTimeout(timer));
};

/**
 * The Sales page's part of cash return and refund (mockup Web 1, 5, 6):
 *
 *   · the return id is made ONCE per opened Return items form (it used to be
 *     made per click), so a double click, a retry or a resend after a dropped
 *     connection makes one return and at most one refund ('RFD-' || id);
 *   · a dropped connection keeps the form open, says it may have gone
 *     through, and Check again re-reads: if the return is there it is done,
 *     if not the same id can be sent again;
 *   · Undo return refused with RETURN_HAS_REFUND opens Web 5; the owner's
 *     "Delete the refund first" opens Web 4 (on the client's page for a named
 *     client, as drawn; here for a walk-in, which has no client page);
 *   · the Returns list's "₹X paid back" figures.
 * Returns stay a direct server call (process_sales_return): not queued.
 */
export default function useReturnRefunds({
  tenantId, userId, isOwner, sales, clients, invoices, salesReturns,
  processSalesReturn, reverseSalesReturn, refetchSales, addNotification, navigate, business, cur = '₹',
}) {
  const online = useOnline();
  const [returnSale, setReturnSale] = useState(null);
  const [returnId, setReturnId] = useState(null);
  const [loading, setLoading] = useState(false);
  const [failure, setFailure] = useState(null);
  const [canRefund, setCanRefund] = useState(null);
  const [refusal, setRefusal] = useState(null);
  const [deleting, setDeleting] = useState(null);
  const [slip, setSlip] = useState(null);
  const [toast, setToast] = useState(null);
  const [refunds, setRefunds] = useState([]);
  // One return id per opened form (lib/writeSession).
  const [session] = useState(() => writeSession(() => generateRef('CRN')));
  const returnsRef = useRef(salesReturns);
  useEffect(() => { returnsRef.current = salesReturns; }, [salesReturns]);

  useEffect(() => {
    let alive = true;
    if (!userId) return undefined;
    readCanRefund(userId).then((v) => { if (alive) setCanRefund(v); });
    return () => { alive = false; };
  }, [userId]);

  // Refunds made with returns, re-read whenever the returns list changes
  // (after a return, an undo, or a refund deleted).
  const loadRefunds = useCallback(async () => {
    if (!tenantId) return;
    const { rows, error } = await readReturnRefunds(supabase, { tenantId });
    if (error) { console.error('[returns] refunds could not be read:', error); return; }
    setRefunds(rows || []);
  }, [tenantId]);
  // The opened bill's GST way and earlier returns, for the form's figure. Asked at every
  // opening; until the answer is there the form is told that its figure is not sure.
  const [known, setKnown] = useState(null);
  const saleId = returnSale?.id;
  useEffect(() => {
    let alive = true;
    if (!tenantId || !saleId) return undefined;
    readReturnBill({ tenantId, saleId }).then((bill) => { if (alive) setKnown({ saleId, bill }); });
    return () => { alive = false; setKnown(null); };
  }, [tenantId, saleId]);
  const knownBill = !saleId ? null : known?.saleId === saleId ? known.bill : ASKING;
  const retKey = (salesReturns || []).map((r) => r.id).join(',');
  useEffect(() => { loadRefunds(); }, [loadRefunds, retKey]);

  const clientName = (id) => (clients || []).find((c) => c.id === id)?.name || '';

  const openReturn = useCallback((sale) => {
    setReturnSale(sale);
    if (sale) setReturnId(session.open()); // once per opened form
    else { session.close(); setReturnId(null); }
    setFailure(null);
  }, [session]);
  const closeReturn = useCallback(() => {
    if (loading) return;
    session.close();
    setReturnSale(null); setReturnId(null); setFailure(null);
  }, [loading, session]);

  const finished = useCallback(async (payload, id) => {
    const sale = returnSale;
    session.close();
    setReturnSale(null); setReturnId(null); setFailure(null);
    const walkIn = !payload.client_id;
    const gaveBack = (walkIn && payload.total_amount > 0) || payload.refund_amount > 0;
    const name = payload.client_name || (walkIn ? 'the customer' : clientName(payload.client_id));
    const toastOf = (title, text = '', refund = null) => ({ id, title, text, refund, name: walkIn ? '' : name, sale });
    // Saved: said at once, with no amount: what the server booked is read after it, for a few seconds at most.
    if (gaveBack) setToast(toastOf('Return saved.')); else addNotification('Return processed, stock restored.', 'success');
    const [booked, back] = await Promise.all([
      withinSeconds(readReturnValue({ tenantId, returnId: id })),
      gaveBack ? withinSeconds(readRefundOfReturn({ tenantId, returnId: id })) : {},
    ]);
    if (booked.error) console.error('[returns] the booked value could not be read:', booked.error);
    // The refund as booked, with its slip. Not read: the form's amount, called that, and no slip.
    if (back.error) console.error('[returns] the money paid back could not be read:', back.error);
    if (gaveBack) {
      const said = (refund) => refundToastText({ amount: refund.amount, method: refund.method, name }, cur);
      const onForm = { amount: walkIn ? payload.total_amount : payload.refund_amount, method: payload.refund_method || 'CASH' };
      setToast((t) => (t?.id !== id ? t : back.refund ? toastOf('Return done.', said(back.refund), back.refund)
        : toastOf('Return saved.', `On the form: ${said(onForm)} The amount booked could not be read back.`)));
    }
    // The server works the value out itself: one that is not the form's is said.
    const note = returnValueNote(payload.total_amount, booked.value, cur);
    if (note) addNotification(note, 'info', 12000);
    loadRefunds();
  }, [returnSale, tenantId, addNotification, cur, loadRefunds]); // eslint-disable-line react-hooks/exhaustive-deps

  const submit = useCallback(async (payload) => {
    if (session.busy) return;
    setLoading(true); setFailure(null);
    // Rust core second opinion on the refund (lib/rustcore/returnShadow): the demo
    // shop with its browser switch only; not waited for, changes and shows nothing.
    runReturnCheck(tenantId, returnSale, payload.items, business?.tax_mode, { known: knownBill, shown: payload.total_amount });
    const out = await session.submit((id) => processSalesReturn({ ...payload, id }), refundFailure);
    setLoading(false);
    if (out.kind === 'done') { await finished(payload, out.id); return; }
    if (out.error) {
      console.error('[returns] process return failed:', out.error);
      setFailure(out.error); // the form stays open with the same id
    }
  }, [session, processSalesReturn, finished, tenantId, returnSale, business, knownBill]);

  // After an unconfirmed save: is the return there?
  const reread = useCallback(async () => {
    await refetchSales?.();
    const { data, error } = await supabase.from('sales_returns').select('id').eq('tenant_id', tenantId).eq('id', returnId).maybeSingle();
    if (error) { setFailure(error); return; }
    if (data || (returnsRef.current || []).some((r) => r.id === returnId)) {
      session.close();
      setReturnSale(null); setReturnId(null); setFailure(null);
      addNotification('The return was saved. Its money and stock are as recorded.', 'success');
      loadRefunds();
      return;
    }
    // Not there: nothing was written; the same id may be sent again.
    setFailure(null);
  }, [session, refetchSales, tenantId, returnId, addNotification, loadRefunds]);

  const retClientId = returnSale ? returnClientOf(returnSale, clients).id : null;
  const readLimit = useCallback((value) => readRefundLimit({
    tenantId, clientId: retClientId, returnValue: value,
  }), [tenantId, retClientId]);

  const undo = useCallback(async (id) => {
    const res = await reverseSalesReturn(id);
    if (!res?.error) {
      addNotification('Return undone. Stock re-deducted, the sale can be edited again.', 'success');
      return;
    }
    const f = refundFailure(res.error);
    if (f.kind === 'hasRefund') {
      const ret = (salesReturns || []).find((r) => r.id === id);
      const { refund } = await readRefundOfReturn({ tenantId, returnId: id });
      setRefusal({
        what: 'undo', refund: refund || null, message: f.message,
        saleRef: ret?.sale_id ? String(ret.sale_id).split('-').pop() : '',
        clientName: ret?.client_name || clientName(ret?.client_id),
      });
      return;
    }
    addNotification(f.kind === 'unconfirmed'
      ? `Couldn't confirm the undo. It may have gone through; the list is read again. (${f.message})`
      : `Undo failed: ${f.message}`, 'error');
    if (f.kind === 'unconfirmed') refetchSales?.();
  }, [reverseSalesReturn, addNotification, salesReturns, tenantId, refetchSales]); // eslint-disable-line react-hooks/exhaustive-deps

  const deleteFirst = (info) => {
    setRefusal(null);
    const r = info.refund;
    if (!r) return;
    if (r.client_id) {
      navigate(`/clients/settle/${r.client_id}`, { state: { deleteRefundId: r.id } });
    } else {
      setDeleting(r);
    }
  };

  const owingOn = returnSale ? owingBillNames({
    sale: returnSale, sales, clientId: retClientId,
    billName: (s) => {
      const inv = (invoices || []).find((i) => i.sale_id === s.id && !i.deleted_at);
      return inv?.invoice_number ? String(inv.invoice_number) : `Sale #${String(s.id).split('-').pop()}`;
    },
  }) : [];
  const client = retClientId ? (clients || []).find((c) => c.id === retClientId) : null;

  const formProps = {
    readLimit, canRefund, online, owingOn, clientBalance: knownBalance(client), failure,
    onReread: reread, cur, known: knownBill,
  };

  const overlays = (
    <>
      <RefundRefusalDialog info={refusal} isOwner={isOwner} cur={cur} onDeleteFirst={deleteFirst} onClose={() => setRefusal(null)} />
      <DeleteRefundDialog refund={deleting} clientName={deleting?.client_id ? clientName(deleting.client_id) : ''} cur={cur}
        deleteRefund={(rid) => deleteClientRefund({ tenantId, refundId: rid }, restRpc)}
        onClose={() => setDeleting(null)}
        onReread={async () => { await loadRefunds(); }}
        onDone={() => { setDeleting(null); loadRefunds(); addNotification('Refund deleted. The cash book entry is off; Undo works as today.', 'success'); }} />
      <RefundDoneToast toast={toast} onClose={() => setToast(null)}
        onPrint={toast?.refund ? () => { setSlip({ refund: toast.refund, name: toast.name }); setToast(null); } : null} />
      {slip && <RefundSlip refund={slip.refund} clientName={slip.name} business={business} onClose={() => setSlip(null)} />}
    </>
  );

  return {
    returnSale, openReturn, closeReturn, submit, loading, formProps, undo,
    paidBack: paidBackByReturn(refunds), overlays,
  };
}
