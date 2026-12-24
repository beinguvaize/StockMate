import { useState, useEffect, useCallback, useRef, useMemo } from 'react';
import { supabase, restRpc, restUpdate, restInsert } from '../lib/supabase';
import { useAuth } from '../context/AuthContext';
import { readCacheThenRevalidate, queueFirst, queueAfterTransportFailure, isOfflineError, decrementCachedStock, isElectron, upsertCachedRow, upsertCachedRows, removeCachedRows } from '../lib/offline/hookAdapter';
import { localFirstEnabled } from '../lib/offline/mode';
import { allOps } from '../lib/offline/outbox';
import { billsHeld } from '../lib/offline/cache';
import { sendReturnAfterBill, sendAfterBill, isBillWaitingError } from '../lib/returnWaitsForBill';
import { generateRef, todayISOInAppTZ } from '../lib/utils';
import { sendSale } from '../lib/saleWrite';
import useRefetchOnFocus from './useRefetchOnFocus';
import { getPlanLimits } from '../lib/tenancy';
import { monthBounds } from '../lib/reportPeriods';
import { realtimeEnabled } from '../lib/realtime';
import { createSalesStore } from '../lib/salesStore';
import { readStore, sharedProbe } from '../lib/readStore';
import { useFreshness, useReadOwner } from './useFreshness';
import { holdGate, heldResult, clientPaymentSalesKeys } from '../lib/moneyGate';
import { createResendKeys, sendSalePayment } from '../lib/resendKeys';
import { sendInvoicePayment, optimisticAfterPayment } from '../lib/invoicePayment';
import { withTimeLimit } from '../lib/writeOutcome';
import { waitingInvoiceRow, saleItemsForInvoice } from '../lib/waitingInvoice';
import { writeDeliveryDetails } from '../lib/deliveryDetails';

// The reads, the merge rules and the column lists live in lib/salesStore.js.
//
// The short version of why: this hook used to re-download the whole sales area
// -- sales with their lines, clients, invoices, returns; about 2 MB over
// several pages -- after every save, on every realtime event from anyone in
// the shop, in every open tab, and on every return to the tab. Each request
// carries ~265 ms of fixed overhead, so the COUNT of requests is what made the
// screens slow. Now:
//   - a save reads back the one record it touched (and its invoice/client),
//   - a realtime event reads the changed row(s) by id, batched,
//   - a return to the tab reads rows changed since the last read,
//   - the full read runs on open, on a manual refresh (`refetch`), and on the
//     first focus of each day.
//
// Phase 4/6 notes that used to sit on the full read (lines from the sale_items
// table via hydrateSales, invoices taking their sale's lines, paging instead of
// a cap, lean = no items on web only) still hold; they moved with the queries.

export const useSales = (tenantId, { plan = 'STARTER', lean = false } = {}) => {
  const { currentUser } = useAuth();
  const owner = useReadOwner();
  // Bills from the copy on this device: desktop, or a web shop with
  // local-first saving on (lib/offline/mode.js). Such a shop reads and keeps
  // the full rows exactly as desktop does, so a sale still waiting to be sent
  // shows in History and survives a reload. Every other web shop: unchanged.
  const localCopy = isElectron() || localFirstEnabled();
  const web = !localCopy;
  const store = useMemo(() => createSalesStore({
    client: supabase,
    tenantId,
    lean,
    electron: localCopy,
    readCacheThenRevalidate,
    cache: { put: upsertCachedRows, remove: removeCachedRows },
    billsHeld,
    today: todayISOInAppTZ,
    owner,
    // Web: a return to the tab asks the shared probe first (lib/syncProbe).
    probe: web && readStore.handles(tenantId, 'sales') ? sharedProbe : null,
    learnRestore: (v) => (readStore.handles(tenantId, 'sales') ? readStore.learnRestore(v) : Promise.resolve(false)),
  // eslint-disable-next-line react-hooks/exhaustive-deps -- owner is stable; web follows tenantId
  }), [tenantId, lean]);
  // The snapshot remembers which store it came from: after a shop switch the
  // first render already shows the new (empty) store, never the old shop's rows.
  const [held, setSnap] = useState(() => ({ store, state: store.state }));
  const snap = held.store === store ? held.state : store.state;
  const salesKey = lean && web ? 'sales:lean' : 'sales:nested';
  const freshness = useFreshness(tenantId, [salesKey, 'clients', 'invoices', 'sales_returns']);
  // A client payment's own lists (lib/moneyGate clientPaymentSalesKeys): the
  // Client Account page holds Edit / Delete / Record payment on these only.
  const paymentFreshness = useFreshness(tenantId, clientPaymentSalesKeys(salesKey));
  const moneyGate = holdGate(freshness);
  // Payment op ids that outlive a failed try (lib/resendKeys), per hook instance.
  const settleKeysRef = useRef(null);
  if (!settleKeysRef.current) settleKeysRef.current = createResendKeys();
  const settleKeys = settleKeysRef.current;
  const tabId = useRef(Math.random().toString(36).slice(2, 8));

  useEffect(() => {
    setSnap({ store, state: store.state });
    const off = store.subscribe((state) => setSnap({ store, state }));
    store.loadAll({ reuse: true });
    // Unsubscribing the last listener disposes the store (deferred a tick so a
    // StrictMode re-mount keeps it). A disposed store drops late results and
    // never writes to the cache, so a shop switch cannot merge the old shop's
    // rows anywhere.
    return off;
  }, [store]);

  const { sales: data, clients, invoices, salesReturns, loading, error, stale } = snap;

  // The full read. What the Refresh buttons and "Try again" call.
  const fetchSales = useCallback(() => store.loadAll(), [store]);
  // Read back just what a save touched. Fire-and-forget at the call sites
  // that must not hold the checkout button; it never throws, and a failure
  // marks the list `stale` instead of un-saying the save.
  const refreshRecords = useCallback((ids) => store.refreshRecords(ids), [store]);
  const clientOfSale = (saleId) => data.find((s) => s.id === saleId)?.shopId ?? null;
  // Money on a client's credit bill is a client payment, which the server
  // spreads over that client's credit bills oldest first: a payment on one
  // bill, or a part paid on a new one, can change an older open bill too.
  // Read the client's open credit bills back, not just the one touched
  // (capped so the read stays one short request).
  const creditBillsOf = (clientId) => (clientId
    ? data.filter((s) => s.shopId === clientId && !s.voided_at && !s.deleted_at
        && String(s.paymentMethod || '').toUpperCase() === 'CREDIT'
        && (Number(s.paidAmount) || 0) < (Number(s.totalAmount) || 0)).map((s) => s.id).slice(0, 200)
    : []);

  // A write that names a bill waits while that bill is still in this
  // device's outbox (lib/returnWaitsForBill): the EXISTING sync is asked to
  // send it, and the write goes once it has left. Nothing here changes the
  // queue, the sync or what is queued.
  const billDeps = () => ({
    localCopy: isElectron() || localFirstEnabled(),
    readOps: allOps,
    flush: async () => (await import('../lib/offline/syncEngine.js')).syncNow(),
    online: () => !(typeof navigator !== 'undefined' && navigator.onLine === false),
  });
  // "Still being saved" for the server's "Sale ... not found" only when this
  // device has the bill; else the server's words stand.
  const knownHere = (saleId) => !!saleId && data.some((s) => s.id === saleId);
  const afterBill = (saleId, rpc, send) => sendAfterBill(billDeps(), saleId, send, {
    rpc, label: 'sales', mapMissing: knownHere(saleId),
  });

  // Back to the tab after 30 s: rows changed since the last read, not all rows.
  const onFocus = useCallback(() => { store.refreshChanged(); }, [store]);
  useRefetchOnFocus(onFocus);

  // ── Realtime — invoices + sales ───────────────────────────────────────
  // Desktop is offline-first: no live websocket — fresh data arrives via
  // the sync engine's pullDeltas (auto every 10 min / Sync Now / reconnect).
  // An event names a row; the store reads that row (batched with any others
  // arriving in the same moment), not the tables.
  useEffect(() => {
    if (!tenantId || !realtimeEnabled('sales')) return;
    const channel = supabase
      .channel(`sales-realtime-${tenantId}-${tabId.current}`)
      .on('postgres_changes', {
        event: '*', schema: 'public', table: 'invoices',
        filter: `tenant_id=eq.${tenantId}`,
      }, (payload) => store.onRealtime('invoices', payload))
      .on('postgres_changes', {
        event: 'INSERT', schema: 'public', table: 'sales',
        filter: `tenant_id=eq.${tenantId}`,
      }, (payload) => store.onRealtime('sales', payload))
      .subscribe();
    return () => { supabase.removeChannel(channel); };
  }, [tenantId, store]);

  // Deprecated in favor of placeSale() returned below, which matches the
  // actual process_sale RPC signature. Kept to preserve the update/remove
  // flow below — not exported. If future callers need a low-level add,
  // delegate to placeSale.
  const add = async (sale) => {
    if (!currentUser?.id) return { error: new Error('add: not authenticated') };
    const items = (sale.items || []).map(i => ({
      id: i.productId || i.id,
      quantity: i.quantity,
      name: i.name,
      rate: i.price ?? i.rate ?? 0,
    }));
    const { error: rpcError } = await restRpc('process_sale', {
      p_id: sale.id,
      p_shop_id: sale.clientId === 'WALKIN' ? null : sale.clientId,
      p_items: items,
      p_total_amount: sale.totalAmount,
      p_payment_method: sale.paymentMethod || 'CASH',
      p_payment_status: sale.status === 'COMPLETED' ? 'PAID' : (sale.status || 'PENDING'),
      p_date: sale.date || todayISOInAppTZ(),
      p_user_id: currentUser.id,
      p_location_id: sale.locationId || null,
      p_tenant_id: tenantId || null,
    });
    if (rpcError) return { error: rpcError };
    await refreshRecords({ saleIds: [sale.id], invoiceSaleIds: [sale.id], clientIds: [sale.clientId] });
    return { success: true };
  };

  const update = async (id, updates) => {
    const { error } = await restUpdate('sales', updates, { id, tenant_id: tenantId });
    if (!error) await refreshRecords({ saleIds: [id], invoiceSaleIds: [id], clientIds: [clientOfSale(id)] });
    return { error };
  };

  // Delete a sale through delete_sale, which reverses the stock (FIFO batches,
  // inventory, movement log), reverses the client's outstanding, and cancels the
  // linked invoice — then hides the sale. A bare soft-delete used to leave stock
  // missing and the invoice showing as a phantom bill.
  //
  // delete_sale (20270134) refuses a bill with a return, a GST invoice or
  // an IRN, and a user without the Sales edit right, in plain words: the
  // error is handed back as is. It needs the server (no offline queue): a
  // bill's stock and money are reversed there and nowhere else. A stall reads
  // as "could not confirm" (withTimeLimit), never as not deleted.
  //
  // A bill still in this device's outbox is uploaded first (afterBill), then
  // deleted; it is never cancelled out of the queue. The time limit covers
  // the delete only, not the wait for the bill.
  const remove = async (id) => {
    let res;
    try {
      res = await afterBill(id, 'delete_sale', () => withTimeLimit(restRpc('delete_sale', {
        p_id: id, p_tenant_id: tenantId, p_user_id: currentUser?.id || null,
      })));
    } catch (err) {
      console.error('[sales] delete_sale failed:', err);
      return { error: err };
    }
    const { error } = res || {};
    if (error) { console.error('[sales] delete_sale refused:', error); return { error }; }
    // The read-back returns the row with deleted_at set, which removes it; the
    // client's other bills move too (their receipts are spread again).
    const clientId = clientOfSale(id);
    const ids = [...new Set([id, ...creditBillsOf(clientId)])];
    refreshRecords({ saleIds: ids, invoiceSaleIds: ids, clientIds: [clientId] });
    return { error: null, success: true };
  };

  const settlePayment = async (saleId, amount) => {
    if (moneyGate.held) return heldResult(moneyGate);
     // One op id per payment (lib/resendKeys): pressing Pay again for the
     // same amount after an error resends the same id, and the server records
     // it once even if the first try had landed.
     // A bill still in the outbox is uploaded first (afterBill).
     const { error } = await afterBill(saleId, 'settle_sale_payment',
       () => sendSalePayment(restRpc, settleKeys, { saleId, amount, tenantId }));
     if (!error) {
       const clientId = clientOfSale(saleId);
       const ids = [...new Set([saleId, ...creditBillsOf(clientId)])];
       await refreshRecords({ saleIds: ids, invoiceSaleIds: ids, clientIds: [clientId] });
     }
     return { error };
  };

  return { 
    data, 
    sales: data, 
    clients, 
    loading, 
    error, 
    refetch: fetchSales,
    // Set when a save was confirmed but reading it back failed, or a change
    // from another till could not be loaded: the list may be behind. The
    // screen shows it with a Refresh (refetch) action.
    stale,
    // Saved copy / updating / refresh failed (hooks/useFreshness.js), and
    // whether settling a payment is held because of it.
    freshness,
    paymentFreshness,
    moneyHold: moneyGate,
    refreshRecords,
    // Accepts a single sale object from the POS. Maps client-side sale shape
    // onto public.process_sale's actual RPC signature:
    //   (p_id, p_shop_id, p_items, p_total_amount, p_payment_method,
    //    p_payment_status, p_date, p_user_id, p_location_id).
    // The RPC resolves tenant_id internally from p_user_id -> users table, so
    // tenantId is not passed. Items must carry {id, quantity, name} — the RPC
    // reads those three keys when deducting stock, so productId is remapped
    // to id here. Errors are returned to the caller instead of swallowed.
    placeSale: async (sale) => {
      if (!sale || typeof sale !== 'object') {
        return { error: new Error('placeSale: sale payload required') };
      }
      if (!currentUser?.id) {
        return { error: new Error('placeSale: not authenticated') };
      }

      const id = sale.id || generateRef('SAL');
      const clientId = sale.clientId === 'WALKIN' ? null : (sale.clientId ?? null);
      const items = (sale.items || []).map(i => ({
        id: i.productId || i.id,
        quantity: i.quantity,
        name: i.name,
        rate: i.price ?? i.rate ?? 0,   // preserve unit price for returns/reports
        // Snapshot tax rate at sale-time so invoices keep correct GST
        // even if the product master is later edited. Default 0 if the
        // caller didn't include it (walk-in non-GST sale).
        taxRate: Number(i.taxRate ?? i.tax_rate ?? 0),
        // Compensation cess rate (ad-valorem %) snapshotted per line for
        // cess goods (autos, aerated drinks, tobacco). 0 for everything else.
        cess: Number(i.cess ?? i.cess_rate ?? 0),
        hsn: i.hsn || i.hsn_code || null,
      }));
      const totalAmount = sale.totalAmount ?? 0;
      const paymentStatus = sale.status === 'COMPLETED' ? 'PAID'
                          : sale.status === 'PARTIAL'   ? 'PARTIAL'
                          : (sale.status || 'PENDING');
      // Caller may pass an explicit paidAmount; let the RPC's
      // p_paid_amount path recompute status + push outstanding balance.
      const paidAmount = typeof sale.paidAmount === 'number' ? sale.paidAmount : null;

      const sourceApp =
        typeof navigator !== 'undefined' && /Electron/i.test(navigator.userAgent)
          ? 'DESKTOP'
          : 'WEB';

      const rpcParams = {
        p_id: id,
        p_shop_id: clientId,
        p_items: items,
        p_total_amount: totalAmount,
        p_discount: Number(sale.discount) || 0,
        p_payment_method: sale.paymentMethod || 'CASH',
        p_payment_status: paymentStatus,
        p_date: sale.date || todayISOInAppTZ(),
        p_user_id: currentUser.id,
        p_location_id: sale.locationId || null,
        p_route_id: sale.routeId || null,
        p_tenant_id: tenantId || null,
        p_delivery_method: sale.fulfillmentType === 'DELIVERY' ? 'DELIVERY' : 'PICKUP',
        p_source_app: sourceApp,
        p_paid_amount: paidAmount,   // null when not set — RPC recomputes from payment_status
        // GST worked out after the order discount (EXCLUSIVE, 20270170). Sent
        // only when it is so, so a bill with nothing to say keeps the call
        // every server version accepts.
        ...(sale.gstAfterDiscount === true ? { p_gst_after_discount: true } : {}),
      };

      // Desktop is offline-first: never wait for the network at the counter.
      // The sale and its follow-up updates are queued ALL OR NOTHING (one
      // IndexedDB transaction, read back before we say so); the sync engine
      // pushes them on the next auto/manual sync.
      //
      // If that local write fails: online -> send to the server below and
      // report what the server says; offline -> "Not saved", and the POS keeps
      // the bill on screen and does not print.
      const discountAmt = Number(sale.discount) || 0;
      // The tender rides on the payload because the POS can no longer write
      // it after the fact when the sale is queued -- there is no server row
      // to update. Queue it as its own op and keep it on the cached row so a
      // reprint before sync still shows what the customer actually handed
      // over, not the capped paidAmount.
      const tendered = sale.amountReceived == null ? null : Number(sale.amountReceived);
      const saleOps = [
        { table: 'process_sale', type: 'rpc', payload: rpcParams },
        discountAmt > 0 ? { table: 'sales', type: 'update', payload: { id, discount: discountAmt } } : null,
        tendered != null && Number.isFinite(tendered)
          ? { table: 'sales', type: 'update', payload: { id, amount_received: tendered } } : null,
      ].filter(Boolean);

      // Queue first wherever bills are kept on the device: desktop (as
      // before) or a web shop with local-first saving on. Ordinary web: the
      // server first, unchanged.
      const out = await sendSale(
        { isElectron: () => isElectron() || localFirstEnabled(), queueFirst, queueAfterTransportFailure, restRpc, isOfflineError },
        { id, rpcParams, saleOps },
      );
      if (out.kind === 'notSaved') return { ...out.stop, id, notSaved: true };
      if (out.kind === 'queued') {
        await decrementCachedStock(items);
        // Optimistic sale row so lists/DayBook reflect it before sync.
        const optimisticPaid = paidAmount ?? (paymentStatus === 'PAID' ? totalAmount : 0);
        await upsertCachedRow('sales', {
          id, tenant_id: tenantId, shopId: clientId, items,
          totalAmount, discount: discountAmt,
          paymentMethod: sale.paymentMethod || 'CASH', paymentStatus,
          paidAmount: optimisticPaid,
          amount_received: tendered,
          date: sale.date || todayISOInAppTZ(), created_at: new Date().toISOString(),
        });
        // Credit/partial sale: bump the client's outstanding in state AND the
        // IDB cache so the balance survives reloads/offline reads before sync.
        const unpaid = Math.max(0, Number(totalAmount) - Number(optimisticPaid));
        if (clientId && unpaid > 0) {
          const curClient = clients.find(c => c.id === clientId);
          if (curClient) {
            const updated = { ...curClient, outstanding_balance: Number(curClient.outstanding_balance || 0) + unpaid };
            await upsertCachedRow('clients', updated);
            store.patchLocal('clients', [updated]);
          }
        }
        // Shown from the local copy until it syncs; nothing to read from the
        // server yet (it does not have the sale).
        store.patchLocal('sales', [{
          id, tenant_id: tenantId, shopId: clientId, items,
          totalAmount, discount: discountAmt,
          paymentMethod: sale.paymentMethod || 'CASH', paymentStatus,
          paidAmount: optimisticPaid, amount_received: tendered,
          date: sale.date || todayISOInAppTZ(), created_at: new Date().toISOString(),
        }]);
        return { success: true, id, queued: true };
      }
      if (out.kind === 'queuedAfterDrop') {
        await decrementCachedStock(items);
        return { success: true, id, queued: true };
      }
      // The server may have recorded it: the POS says it could not confirm.
      if (out.kind === 'unconfirmed') return { error: out.error, id, unconfirmed: true };
      if (out.kind === 'rejected') return { error: out.error };

      // source_app and the discount are saved by process_sale itself, in the
      // same call as the bill (p_discount -> sales.discount). There is no
      // second write: it used to be a follow-up UPDATE whose failure was only
      // logged while the screen said the sale saved.
      // Read back this one sale (lines, totals, totalCogs, paid, status,
      // invoice_id), the invoice process_sale may have written, and the
      // client whose balance moved. Fire-and-forget: the checkout button does
      // not wait, and a failed read marks the list stale, never the sale.
      // process_sale writes an invoice only for a named client with money
      // outstanding, so a walk-in sale is ONE read.
      const others = String(sale.paymentMethod || '').toUpperCase() === 'CREDIT' ? creditBillsOf(clientId) : [];
      const readIds = [...new Set([id, ...others])];
      refreshRecords({ saleIds: readIds, invoiceSaleIds: clientId ? readIds : [], clientIds: [clientId] });
      return { success: true, id };
    },
    dispatchSale: async (saleId) => {
      if (!currentUser?.id) return { error: new Error('Not authenticated') };
      const { error } = await restRpc('dispatch_sale', {
        p_sale_id: saleId,
        p_user_id: currentUser.id,
      });
      if (error) return { error };
      await refreshRecords({ saleIds: [saleId], invoiceSaleIds: [saleId] });
      return { success: true };
    },
    updateSale: update,
    salesReturns,
    // Edit a posted sale with full stock/ledger re-sync. Maps the POS sale
    // shape onto edit_sale, which reverses the original sale's stock + FEFO
    // batch + auto-invoice effects then re-applies the new items atomically.
    editSale: async (id, sale) => {
      if (!id) return { error: new Error('editSale: id required') };
      if (!currentUser?.id) return { error: new Error('editSale: not authenticated') };
      const clientId = sale.clientId === 'WALKIN' ? null : (sale.clientId ?? null);
      const items = (sale.items || []).map(i => ({
        id: i.productId || i.id,
        quantity: i.quantity,
        name: i.name,
        rate: i.price ?? i.rate ?? 0,
        taxRate: Number(i.taxRate ?? i.tax_rate ?? 0),
        // Compensation cess rate (ad-valorem %) snapshotted per line for
        // cess goods (autos, aerated drinks, tobacco). 0 for everything else.
        cess: Number(i.cess ?? i.cess_rate ?? 0),
        hsn: i.hsn || i.hsn_code || null,
      }));
      const paymentStatus = sale.status === 'COMPLETED' ? 'PAID'
                          : sale.status === 'PARTIAL'   ? 'PARTIAL'
                          : (sale.status || 'PAID');
      const paidAmount = typeof sale.paidAmount === 'number' ? sale.paidAmount : null;
      const editParams = {
        p_id:             id,
        p_items:          items,
        p_total_amount:   sale.totalAmount ?? 0,
        p_payment_method: sale.paymentMethod || 'CASH',
        p_payment_status: paymentStatus,
        p_paid_amount:    paidAmount,
        p_date:           sale.date || todayISOInAppTZ(),
        p_shop_id:        clientId,
        p_user_id:        currentUser.id,
        p_tenant_id:      tenantId || null,
        // The edited total's rule (see placeSale). Not sent: the old rule.
        ...(sale.gstAfterDiscount === true ? { p_gst_after_discount: true } : {}),
        // Saved by edit_sale in the same call (20270179). Always sent: 0
        // clears a discount taken off on the edit.
        p_discount:       Number(sale.discount) || 0,
      };
      // Desktop offline-first: queue the edit RPC (discount inside it); sync
      // engine replays it. Local write failed: online -> server below,
      // offline -> "Not saved".
      if (isElectron()) {
        const q = await queueFirst([
          { table: 'edit_sale', type: 'rpc', payload: editParams },
        ], `editSale ${id}`);
        if (q.stop) return { ...q.stop, id, notSaved: true };
        if (q.queued) {
          // Unchanged: desktop re-reads its local cache (and revalidates).
          fetchSales();
          return { success: true, id, queued: true };
        }
      }
      // A bill still in the outbox (web local-first) is uploaded first, else
      // edit_sale is refused for a sale it does not have (afterBill).
      const { error } = await afterBill(id, 'edit_sale', () => restRpc('edit_sale', editParams));
      if (error) {
        console.error('editSale RPC Error:', error);
        // Not sent, or refused for a bill not on the server yet: nothing was
        // written. Before isOfflineError, which reads ANY error as "may have
        // gone through" while the browser is offline.
        if (isBillWaitingError(error)) return { error, id };
        // No answer from the server: the edit may have committed. Say so and
        // re-read the bill, never "Not saved".
        if (isOfflineError(error)) {
          refreshRecords({ saleIds: [id], invoiceSaleIds: [id], clientIds: [clientId, clientOfSale(id)] });
          return { error, id, unconfirmed: true };
        }
        return { error };
      }
      // The client may have changed on the edit: both balances moved.
      await refreshRecords({ saleIds: [id], invoiceSaleIds: [id], clientIds: [clientId, clientOfSale(id)] });
      return { success: true, id };
    },
    deleteSale: remove,
    settleSale: settlePayment,
    // --- Invoice API ---
    // Invoices table stores GST-billing metadata separate from sales/POS. The
    // Invoices page composes a rich draft (grand_total, cgst/sgst/igst, HSN
    // line items). We whitelist fields that match the public.invoices schema
    // and drop anything else (amount_in_words, notes, paymentMethod, etc.)
    // so the insert doesn't fail on unknown columns.
    invoices,
    // Delivery details for an invoice process_sale already wrote. Updating that
    // row is what keeps a credit delivery to ONE invoice -- writing a second
    // document just to carry the address is how the duplicates started.
    //
    // The bill may still be in this device's outbox: the write waits for it
    // (the existing sync sends it), and a PATCH that matched no invoice is a
    // failure, not a quiet success (lib/deliveryDetails).
    updateInvoiceDelivery: async (invoiceId, fields, { saleId = null } = {}) => {
      if (!tenantId) return { error: new Error('updateInvoiceDelivery: no tenant') };
      const billId = saleId || (String(invoiceId || '').startsWith('INV-') ? String(invoiceId).slice(4) : null);
      const { error } = await writeDeliveryDetails({
        billDeps: billDeps(),
        patch: (id, f) => restUpdate('invoices', f, { id, tenant_id: tenantId }, { expectRow: true }),
      }, { invoiceId, saleId: billId, fields });
      if (error) return { error };
      // Delivery fields only, no money: shown from what was sent. An invoice
      // not on screen yet (its bill was just uploaded) is read back.
      const cur = invoices.find((i) => i.id === invoiceId);
      if (cur) store.patchLocal('invoices', [{ ...cur, ...fields }]);
      else if (billId) {
        Promise.resolve(refreshRecords({ invoiceSaleIds: [billId] }))
          .catch((err) => console.warn('[delivery] reading the invoice back failed:', err));
      }
      return { success: true };
    },

    // The invoice of a bill placeSale just QUEUED on this device (New invoice
    // screen): the row the server will write on sync, without its number
    // (lib/waitingInvoice). Put in the device copy and on screen so the
    // Invoices list shows it at once. Nothing is sent: the queued bill
    // carries it. Returns the row, or null when the server will write none.
    addWaitingInvoice: async ({ saleId, clientId, items, totalAmount, paidAmount, date }) => {
      const client = clientId ? (clients.find((c) => c.id === clientId) || null) : null;
      const row = waitingInvoiceRow({
        saleId, tenantId, client, items: saleItemsForInvoice(items || []),
        totalAmount, paidAmount, date: date || todayISOInAppTZ(),
      });
      if (!row) return null;
      try {
        await upsertCachedRow('invoices', row);
      } catch (err) {
        // The bill is queued either way; only the device copy of its invoice
        // is missing, so it shows after the sync instead of now.
        console.error('[addWaitingInvoice] could not keep the waiting invoice on this device:', err);
      }
      store.patchLocal('invoices', [row]);
      return row;
    },

    createInvoice: async (draft) => {
      if (!tenantId) return { error: new Error('createInvoice: no tenant') };

      // ── Plan limit enforcement ──
      const { maxInvoices } = getPlanLimits(plan);
      if (maxInvoices !== -1) {
        const now = new Date();
        const { from: monthStart, to: monthEnd } = monthBounds(now);
        const { count } = await supabase
          .from('sales')
          .select('id', { count: 'exact', head: true }).is('deleted_at', null)
          .eq('tenant_id', tenantId)
          .gte('date', monthStart)
          .lte('date', monthEnd);
        if ((count || 0) >= maxInvoices) {
          return {
            error: new Error(
              `Monthly invoice limit reached (${maxInvoices} invoices on ${plan} plan). Upgrade to Professional for unlimited invoices.`
            ),
            limitReached: true,
          };
        }
      }
      const id = draft.id || generateRef('INV');
      // Always mint canonical INV/<FY>/<NNNN> via the shared issuer RPC.
      // Old path hand-rolled "#<TAIL>" which produced rows like "#UK8OC9"
      // and broke search / sort / GST filings. Fall back to the legacy
      // tail format only if the RPC fails (offline, rare).
      let invoiceNumber = draft.invoice_number;
      if (!invoiceNumber) {
        try {
          const { data: issued, error: issueErr } = await restRpc(
            'issue_invoice_number',
            { p_tenant_id: tenantId, p_series: 'INV' }
          );
          if (issueErr) throw issueErr;
          invoiceNumber = issued;
        } catch (e) {
          // eslint-disable-next-line no-console
          console.warn('[createInvoice] issue_invoice_number failed, falling back', e);
          invoiceNumber = `INV-${id.split('-').pop()}`;
        }
      }
      const row = {
        id,
        tenant_id: tenantId,
        invoice_number: invoiceNumber,
        client_id: draft.client_id ?? draft.clientId ?? null,
        client_name: draft.client_name ?? null,
        sale_id: draft.sale_id ?? null,
        items: draft.items ?? [],
        taxable_amount: draft.taxable_amount ?? draft.subtotal ?? 0,
        discount_total: draft.discount_total ?? 0,
        tax_total: draft.tax_total ?? 0,
        cgst_amount: draft.cgst_amount ?? 0,
        sgst_amount: draft.sgst_amount ?? 0,
        igst_amount: draft.igst_amount ?? 0,
        round_off: draft.round_off ?? 0,
        grand_total: draft.grand_total ?? 0,
        amount: draft.grand_total ?? draft.amount ?? 0,
        paid_amount: draft.paid_amount ?? 0,
        status: draft.status ?? 'ISSUED',
        payment_status: draft.payment_status ?? 'UNPAID',
        invoice_date: draft.invoice_date ?? (draft.date || todayISOInAppTZ()),
        due_date: draft.due_date ?? draft.dueDate ?? null,
        date: draft.date ?? new Date().toISOString(),
        // Delivery tracking
        delivery_required: draft.delivery_required ?? false,
        delivery_status:   draft.delivery_status   ?? null,
        delivery_address:  draft.delivery_address  ?? null,
        delivery_zone:     draft.delivery_zone      ?? null,
        delivery_date:     draft.delivery_date      ?? null,
        delivery_notes:    draft.delivery_notes     ?? null,
        delivery_fee:      draft.delivery_fee       ?? 0,
        is_interstate:     draft.is_interstate      ?? false,
      };
      const { error: insErr } = await restInsert('invoices', row);
      if (insErr) {
        console.error('createInvoice error:', insErr);
        return { error: insErr };
      }
      // Shown at once from the row we built, then replaced by the server's
      // copy (and the client's balance) from the read-back.
      store.patchLocal('invoices', [row]);
      refreshRecords({ invoiceIds: [id], clientIds: [row.client_id] });
      return { success: true, data: row };
    },
    // Manually trigger e-invoice IRN generation for a given invoice.
    // Idempotent — re-running on an invoice with a queued/successful job
    // returns the existing job.
    enqueueIrn: async (invoiceId) => {
      if (!invoiceId) return { error: new Error('enqueueIrn: invoiceId required') };
      if (!currentUser?.id) return { error: new Error('enqueueIrn: not authenticated') };
      const { data, error } = await restRpc('enqueue_irn_request', {
        p_invoice_id: invoiceId,
        p_user_id:    currentUser.id,
      });
      if (error) return { error };
      // IRN status only; no balance moved.
      await refreshRecords({ invoiceIds: [invoiceId], discoverClients: false });
      return { success: true, ...data };
    },

    // Convert an existing POS sale into a full GST invoice.
    // Atomic + idempotent via SQL RPC. Re-running on a sale that already has
    // an invoice returns the existing invoice without burning a number.
    convertSaleToInvoice: async (saleId, opts = {}) => {
      if (!saleId) return { error: new Error('convertSaleToInvoice: saleId required') };
      if (!currentUser?.id) return { error: new Error('convertSaleToInvoice: not authenticated') };
      // A bill still in the outbox is uploaded first (afterBill).
      const { data, error } = await afterBill(saleId, 'convert_sale_to_invoice', () => restRpc('convert_sale_to_invoice', {
        p_sale_id:         saleId,
        p_user_id:         currentUser.id,
        p_client_id:       opts.client_id        ?? null,
        p_client_name:     opts.client_name      ?? null,
        p_gstin:           opts.gstin            ?? null,
        p_address:         opts.address          ?? null,
        p_place_of_supply: opts.place_of_supply  ?? null,
        p_series:          opts.series           ?? 'INV',
        p_due_days:        opts.due_days         ?? 0,
        p_notes:           opts.notes            ?? null,
        p_phone:           opts.phone            ?? null,
      }));
      if (error) return { error };
      await refreshRecords({ saleIds: [saleId], invoiceSaleIds: [saleId], clientIds: [opts.client_id, clientOfSale(saleId)] });
      return { success: true, ...data };
    },
    processSalesReturn: async (ret) => {
      if (!tenantId) return { error: new Error('processSalesReturn: no tenant') };
      // A bill still in this device's outbox is sent first (the existing
      // sync), else the server refuses the return for a missing sale
      // (lib/returnWaitsForBill).
      const { error: rpcErr } = await sendReturnAfterBill(billDeps(), ret.sale_id || null, () => restRpc('process_sales_return', {
        p_id:           ret.id,
        p_tenant_id:    tenantId,
        p_sale_id:      ret.sale_id || null,
        p_invoice_id:   ret.invoice_id || null,
        p_client_id:    ret.client_id || null,
        p_client_name:  ret.client_name || null,
        p_items:        ret.items,
        p_total_amount: ret.total_amount,
        p_reason:       ret.reason || null,
        p_date:         ret.date,
        // Cash return and refund (20270189). Sent only when money goes back:
        // a named client's return with neither stays all credit, as before;
        // a walk-in's is refunded in full by the server (method as chosen).
        ...(ret.refund_amount > 0 ? { p_refund_amount: ret.refund_amount } : {}),
        ...(ret.refund_method ? { p_refund_method: ret.refund_method } : {}),
      }));
      if (rpcErr) {
        console.error('[sales] process_sales_return failed:', rpcErr);
        // Not sent, or refused for a bill not on the server yet: nothing was
        // written. Checked before isOfflineError, which reads ANY error as
        // "may have gone through" while the browser is offline.
        if (isBillWaitingError(rpcErr)) return { error: rpcErr };
        // No answer: it may have committed. Read the return back (the id is
        // the form's own, so a resend cannot make a second one).
        if (isOfflineError(rpcErr)) {
          refreshRecords({
            returnIds: [ret.id], saleIds: [ret.sale_id], invoiceIds: [ret.invoice_id],
            invoiceSaleIds: [ret.sale_id], clientIds: [ret.client_id, clientOfSale(ret.sale_id)],
          });
          return { error: rpcErr, unconfirmed: true };
        }
        return { error: rpcErr };
      }
      await refreshRecords({
        returnIds: [ret.id], saleIds: [ret.sale_id], invoiceIds: [ret.invoice_id],
        invoiceSaleIds: [ret.sale_id], clientIds: [ret.client_id, clientOfSale(ret.sale_id)],
      });
      return { success: true };
    },
    // Undo a sales return — re-deducts the restocked qty, restores the
    // client's outstanding, and removes the credit note. Lets the original
    // sale be edited again (edit_sale refuses sales that still have a return).
    reverseSalesReturn: async (returnId) => {
      if (!tenantId) return { error: new Error('reverseSalesReturn: no tenant') };
      const { error } = await restRpc('reverse_sales_return', {
        p_return_id: returnId,
        p_tenant_id: tenantId,
      });
      if (error) return { error };
      // reverse_sales_return HARD-deletes the return: it is removed here by
      // id, since no read can return it.
      const ret = salesReturns.find((r) => r.id === returnId);
      await refreshRecords({
        removedReturnIds: [returnId], saleIds: [ret?.sale_id], invoiceIds: [ret?.invoice_id],
        invoiceSaleIds: [ret?.sale_id], clientIds: [ret?.client_id, clientOfSale(ret?.sale_id)],
      });
      return { success: true };
    },
    // Record payment on an invoice (Invoices page and Invoice detail), full or
    // part: ONE call to the server's payment function (lib/invoicePayment) --
    // settle_client_payment on the bill for a client's invoice, else
    // settle_sale_payment -- never a write of the invoice row. Queued first
    // where bills are kept on the device; held online on an unconfirmed figure.
    recordInvoicePayment: async (invoice, amount) => {
      if (!tenantId) return { error: new Error('recordInvoicePayment: no tenant') };
      const sale = invoice?.sale_id ? (data.find((s) => s.id === invoice.sale_id) || null) : null;
      const out = await sendInvoicePayment({
        localCopy: isElectron() || localFirstEnabled(),
        offline: () => typeof navigator !== 'undefined' && navigator.onLine === false,
        gate: moneyGate,
        keys: settleKeys,
        restRpc,
        queueFirst,
        queueAfterTransportFailure,
        isOfflineError,
      }, {
        invoice, sale, amount, tenantId,
        userId: currentUser?.id || null,
        today: todayISOInAppTZ(),
      });

      if (out.kind === 'held') return { error: out.error, held: true };
      if (out.kind === 'refused' || out.kind === 'rejected') return { error: out.error };
      if (out.kind === 'notSaved') return { ...out.stop, notSaved: true };
      // The server may have it: said as "could not confirm", with a re-read.
      if (out.kind === 'unconfirmed') return { error: out.error, unconfirmed: true };

      const clientId = out.plan.clientId;
      if (out.kind === 'queued') {
        // On the device: move the invoice, its bill and the client on screen
        // AND in the device copy, so a reload or an offline read keeps them.
        const client = clientId ? (clients.find((c) => c.id === clientId) || null) : null;
        const rows = optimisticAfterPayment({ invoice, sale, client, amount: out.plan.amount });
        await upsertCachedRow('invoices', rows.invoice);
        store.patchLocal('invoices', [rows.invoice]);
        if (rows.sale) {
          await upsertCachedRow('sales', rows.sale);
          store.patchLocal('sales', [rows.sale]);
        }
        if (rows.client) {
          await upsertCachedRow('clients', rows.client);
          store.patchLocal('clients', [rows.client]);
        }
        return { success: true, queued: true };
      }
      if (out.kind === 'queuedAfterDrop') return { success: true, queued: true };

      // Sent: read back what the server wrote -- the bill, its invoices, the
      // client, and the client's other open credit bills (a receipt can move
      // them too).
      const ids = [...new Set([out.plan.saleId, ...creditBillsOf(clientId)])];
      await refreshRecords({ saleIds: ids, invoiceSaleIds: ids, invoiceIds: [invoice.id], clientIds: [clientId] });
      return { success: true };
    },
  };
};
