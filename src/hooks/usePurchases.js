import { useState, useEffect, useCallback, useRef } from 'react';
import { supabase, restRpc, restUpdate, restInsert } from '../lib/supabase';
import { normalizeNumericRows } from '../lib/numeric';
import { fetchWithCache, queueFirst, queueAfterTransportFailure, upsertCachedRow, isOfflineError, readCacheThenRevalidate, isElectron } from '../lib/offline/hookAdapter';
import { fetchAllPages } from '../lib/fetchAllPages';
import { createLateCopyGuard } from '../lib/lateCopy';
import { dueOf, newSupplierPaymentId } from '../lib/bills';
import { waitingPurchaseRow, queuedPurchases } from '../lib/waitingPurchases';
import { lookUpFailedPayment } from '../lib/supplierPaymentLookup';
import { useWaitingSupplierPayments } from './useWaitingSupplierPayments';
import { changeNote, forgetNote, noteOf, writeNote } from '../lib/supplierPaymentJournal';
import { inTheWayWords, moreThanLeft, notReadBack, refusedInTheWay, waitingByLine, waitingForSupplier } from '../lib/waitingSupplierPayments';
import { owedFromClosing, supplierLedgerFor } from '../lib/supplierOwed';
import { sharedNames } from '../lib/supplierMatch';
import { holdForPayment, metOnTheWay, notSent, onPaymentOnTheWay } from '../lib/paymentOnTheWay';
import { differs, paidOnServer, sumPaid } from '../lib/paidOnServer';
import { editSupplierPaymentKeepingDetails } from '../lib/editSupplierPayment';
import { realtimeEnabled } from '../lib/realtime';
import useRefetchOnFocus from './useRefetchOnFocus';
import { useOffline } from '../context/OfflineContext';
import { useLeftQueue } from './useLeftQueue';
import { useFreshness, useReadOwner, focusRefresh } from './useFreshness';
import { holdGate, heldResult } from '../lib/moneyGate';
import { byCreatedDesc, byName } from '../lib/recordMerge';
import { withTimeLimit, WRITE_TIME_LIMIT_MS } from '../lib/writeOutcome';

const EMPTY = Object.freeze([]);
const NO_IDS = Object.freeze(new Set());
const alive = (r) => !r.deleted_at;
import { taxColumnsFromProbe, gatedPurchaseTaxParams, gatedLineTaxKeys } from '../lib/purchaseLineTax';
import { serverHasBillGst } from '../lib/purchaseGstBill';
import { couldNotLeave, noConnection, noNetwork, rememberAnswer, rememberedYes } from '../lib/purchaseGstAnswers';
import { localFirstEnabled } from '../lib/offline/mode';
import { withStatus } from '../lib/serverReach';
import { formatCurrency, todayISOInAppTZ } from '../lib/utils';

const PURCHASE_NUMERIC = ['quantity', 'total_amount', 'paid_amount', 'unit_price', 'tax'];
const RETURN_NUMERIC   = ['quantity', 'total_amount', 'unit_price'];
const SUPPLIER_NUMERIC = ['balance', 'outstanding_balance'];

// Options let a consumer skip the heavy secondary fetches it doesn't use:
//   withReturns  — purchase_returns (Dashboard/Suppliers don't need it)
//   withPayments — supplier_payments, .limit(500) (Dashboard/Purchases don't)
// Both default true → existing callers unchanged.
//   withWaiting  — the purchases that wait in this computer's queue are on the list too
//                  (the Purchases page). Other pages work out what is owed and pay from
//                  the server's rows alone. `unsent` then has the ids the server does not have:
//                  on the web a payment goes straight there, so these cannot be paid yet.
export const usePurchases = (tenantId, { withReturns = true, withPayments = true, withWaiting = false } = {}) => {
  const [data, setData] = useState([]);
  const [purchaseReturns, setPurchaseReturns] = useState([]);
  const [supplierPayments, setSupplierPayments] = useState([]);
  const [suppliers, setSuppliers] = useState([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState(null);
  const tabId = useRef(Math.random().toString(36).slice(2, 8));
  const initialLoadDone = useRef(false);
  const fetchRef = useRef(null);
  const [loadedFor, setLoadedFor] = useState(null);
  const tenantRef = useRef(tenantId);
  tenantRef.current = tenantId;
  const owner = useReadOwner();
  const [lateCopy] = useState(() => createLateCopyGuard());
  const turns = useRef({ last: 0, shown: {} });
  // purchase_returns (capped at 200) and supplier_payments (not covered by the
  // change check) are re-read whole; purchases and suppliers are patched.
  const purchaseKeys = ['purchases', 'suppliers', ...(withReturns ? ['purchase_returns'] : []), ...(withPayments ? ['supplier_payments'] : [])];
  const freshness = useFreshness(tenantId, purchaseKeys);

  // The waiting ones, by id. As they were when the last read began, and what was queued since: one that was sent
  // while the server worked out its answer is not in that answer.
  const waiting = useRef(new Map());
  // Left the queue: they stay on the list until the server answers a read asked after that. A read that fails, or
  // one asked before, does not take them away. upTo: the last read that was asked before.
  const sent = useRef(new Map());
  const suppliersNow = useRef(suppliers);
  suppliersNow.current = suppliers;
  // One made from what is to be sent has its supplier's id only: the name is on this shop's supplier list.
  const named = useCallback((rows) => {
    const name = (r) => (r.supplier_name || !r.supplier_id || !(waiting.current.has(r.id) || sent.current.has(r.id)) ? null
      : suppliersNow.current.find((s) => s.id === r.supplier_id && s.tenant_id === r.tenant_id)?.name);
    return rows.some(name) ? rows.map((r) => (name(r) ? { ...r, supplier_name: name(r) } : r)) : rows;
  }, []);
  useEffect(() => { if (withWaiting) setData(named); }, [suppliers, withWaiting, named]);
  const andWaiting = useCallback((rows) => {
    const have = new Set(rows.map((r) => r.id));
    const more = withWaiting ? [...waiting.current.values(), ...[...sent.current.values()].map((x) => x.row)].filter((r) => r.tenant_id === tenantId && !have.has(r.id)) : [];
    return more.length ? named([...normalizeNumericRows(more, PURCHASE_NUMERIC), ...rows]) : rows;
  }, [tenantId, withWaiting, named]);
  // Of the ones that waited here, those that are not in the server's last answer. On the desktop app none: a
  // payment waits behind its purchase there.
  const [unsent, setUnsent] = useState(NO_IDS);
  const waited = useRef(new Set());
  const onServer = useRef(new Set());
  const sayUnsent = useCallback(() => {
    if (isElectron()) return;
    for (const id of waiting.current.keys()) waited.current.add(id);
    const now = [...waited.current].filter((id) => !onServer.current.has(id));
    setUnsent((was) => (was.size === now.length && now.every((id) => was.has(id)) ? was : new Set(now)));
  }, []);
  // One left the queue (sent, or refused): the list is read again, so that a sent one can be paid.
  const [server] = useState(() => ({ has: (id) => onServer.current.has(id) }));
  const { tell: tellQueue, add: addToQueue } = useLeftQueue(tenantId, { shown: server, refetch: (opts) => fetchRef.current?.(opts) });
  const readWaiting = useCallback(async (upTo = turns.current.last) => {
    const before = [...waiting.current.keys()];
    const { waiting: now, refused } = await queuedPurchases(tenantId);
    if (tenantRef.current !== tenantId) return;
    const since = [...waiting.current].filter(([id]) => !before.includes(id));
    const next = new Map([...since, ...now.map((r) => [r.id, r])]);
    for (const [id, row] of waiting.current) {
      if (!next.has(id) && !refused.some((r) => r.id === id) && !((turns.current.shown.purchases || 0) > upTo)) sent.current.set(id, { row, upTo });
    }
    waiting.current = next;
    sayUnsent();
    setData(andWaiting);   // the server may have answered first
    if (!isElectron()) tellQueue([...waiting.current.values()], refused);
  }, [tenantId, andWaiting, sayUnsent, tellQueue]);

  // onRead: called when the server's purchases of this read are shown, or the read has failed.
  const fetchPurchases = useCallback(async (opts) => {
    if (!tenantId) {
      setLoading(false);
      return;
    }
    const reuse = opts?.reuse === true;
    const mine = (fn) => (rows) => { if (tenantRef.current === tenantId) fn(rows); };
    // The server's answers, in the order they were asked: one from before a save
    // that comes after a newer one is not shown.
    const no = ++turns.current.last;
    const inTurn = (list, show) => (rows) => {
      if (no < (turns.current.shown[list] || 0)) return;
      if (!reuse) turns.current.shown[list] = no;   // reuse may be the shared copy, not an answer
      show(rows);
    };
    const read = () => opts?.onRead?.();
    const begun = lateCopy.begin();
    const load = {
      server: (list, show) => begun.server(list, inTurn(list, show)),
      copy: (list, show) => begun.copy(list, localFirstEnabled() ? show : inTurn(list, show)),
    };
    const shared = (key, delta) => ({ key, tenantId, reuse, owner, delta: delta ? { client: supabase, keep: alive, ...delta } : null });
    setError(null);
    let answer = null;   // the server's own rows: the list it is shown with may have this device's put back
    const queue = withWaiting && readWaiting(no - 1).catch((err) => console.error('[purchases] what waits to be sent could not be read:', err));
    try {
      const [purCached, supCached, retCached] = await Promise.all([
        readCacheThenRevalidate(
          'purchases',
          // Was .limit(200) against 277 rows on the largest tenant, so the
          // Purchases list could not show every bill it had and the page's own
          // totals covered the newest 200.
          async () => {
            let res;
            try {
              res = await fetchAllPages(() => supabase.from('purchases').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('created_at', { ascending: false, nullsFirst: false }), { label: 'purchases' });
              answer = res?.data || null;
              return res;
            } finally { if (!res || res.error) read(); }
          },
          mine((rows) => { load.server('purchases', (r) => {
            if (withWaiting && answer) {
              onServer.current = new Set(answer.map((x) => x.id));
              for (const [id, x] of sent.current) if (onServer.current.has(id) || no > x.upTo) sent.current.delete(id);
              sayUnsent();
            }
            setData(andWaiting(normalizeNumericRows(r, PURCHASE_NUMERIC)));
          })(rows); read(); }),
          shared('purchases', { compare: byCreatedDesc }),
        ),
        readCacheThenRevalidate(
          'suppliers',
          // Paged, and asked exactly as usePeople asks it: on the Dashboard the
          // two share one request (lib/requestShare.js). It was a bare select,
          // so past 1000 suppliers the list stopped silently.
          () => fetchAllPages(() => supabase.from('suppliers').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'suppliers' }),
          mine(load.server('suppliers', (rows) => setSuppliers(normalizeNumericRows(rows, SUPPLIER_NUMERIC)))),
          shared('suppliers', { compare: byName }),
        ),
        withReturns
          ? readCacheThenRevalidate(
              'purchase_returns',
              () => fetchAllPages(() => supabase.from('purchase_returns').select('*').eq('tenant_id', tenantId).is('deleted_at', null).order('created_at', { ascending: false }).order('id'), { label: 'purchase_returns' }),
              mine(load.server('purchase_returns', (rows) => setPurchaseReturns(normalizeNumericRows(rows, RETURN_NUMERIC)))),
              shared('purchase_returns'),
            )
          : Promise.resolve([]),
        isElectron() ? null : queue,   // with the first list: what is not sent yet is not shown as a bill to pay
      ]);

      if (tenantRef.current !== tenantId) return;   // the shop changed meanwhile
      setLoadedFor(tenantId);
      load.copy('purchases', (rows) => setData(andWaiting(normalizeNumericRows(rows, PURCHASE_NUMERIC))))(purCached);
      // Device first: that was this device's copy, and the server is asked only when there is a connection.
      if (!localFirstEnabled() || navigator.onLine === false) read();
      load.copy('suppliers', (rows) => setSuppliers(normalizeNumericRows(rows, SUPPLIER_NUMERIC)))(supCached);
      if (withReturns) load.copy('purchase_returns', (rows) => setPurchaseReturns(normalizeNumericRows(rows, RETURN_NUMERIC)))(retCached);

      // Render immediately from cache; supplier_payments revalidates in background.
      setLoading(false);
      initialLoadDone.current = true;

      if (withPayments) {
        readCacheThenRevalidate(
          'supplier_payments',
          // deleted_at matters here now: apply_supplier_advances soft-deletes an
          // advance once it has been spent across bills, replacing it with
          // allocation rows. Without this filter the spent advance kept
          // rendering as an on-account credit alongside the allocations that
          // replaced it — HASSAN's consumed Rs 2,390 was counted twice, showing
          // a closing balance of Rs 3,420 against a real Rs 5,810.
          // Every sibling fetch above already filters it; this one did not.
          // Every payment, a page at a time: what is owed is worked out from them.
          () => fetchAllPages(() => supabase.from('supplier_payments').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('date', { ascending: false }).order('id'), { label: 'supplier_payments' }),
          mine(load.server('supplier_payments', (rows) => setSupplierPayments(rows))),
          shared('supplier_payments'),
        ).then(mine(load.copy('supplier_payments', setSupplierPayments)));
      }
    } catch (err) {
      console.error("usePurchases Fetch Error:", err);
      setError(err.message);
      setLoading(false);
      initialLoadDone.current = true;
    }
  }, [tenantId, withReturns, withPayments, withWaiting, owner, lateCopy, andWaiting, readWaiting, sayUnsent]);

  fetchRef.current = fetchPurchases;

  const { waiting: waitingPayments, readNow: readWaitingPayments, takeBack: takeBackPayment } = useWaitingSupplierPayments(tenantId, { purchases: data, supplierPayments, turns, refetch: fetchPurchases });

  // The header's count changes with the queue.
  const { pendingCount, failedCount } = useOffline();
  const counted = useRef(null);
  useEffect(() => {
    const count = `${pendingCount}|${failedCount}`;
    const first = counted.current === null || counted.current === count;
    counted.current = count;
    if (first || !withWaiting || isElectron()) return;
    readWaiting().catch((err) => console.error('[purchases] what waits to be sent could not be read:', err));
  }, [pendingCount, failedCount, withWaiting, readWaiting]);

  useEffect(() => {
    initialLoadDone.current = false;
    fetchRef.current?.({ reuse: true });
  }, [tenantId]);

  const purchaseKeyStr = purchaseKeys.join('|');
  const onFocus = useCallback(() => focusRefresh(tenantId, purchaseKeyStr.split('|'), fetchPurchases), [tenantId, purchaseKeyStr, fetchPurchases]);
  useRefetchOnFocus(onFocus);

  // Paying a supplier, and editing or deleting a payment, wait while the
  // figures on screen are a saved copy (lib/moneyGate.js).
  const moneyGate = holdGate(freshness);

  // Auto-retry once after 4 s if initial fetch fails (handles DB cold-start)
  useEffect(() => {
    if (!error) return;
    const t = setTimeout(() => { fetchRef.current?.(); }, 4000);
    return () => clearTimeout(t);
  }, [error]);

  // ── Realtime — purchases + purchase_returns ───────────────────────────
  useEffect(() => {
    if (!tenantId || !realtimeEnabled('purchases')) return;
    const channel = supabase
      .channel(`purchases-realtime-${tenantId}-${tabId.current}`)
      .on('postgres_changes', {
        event: '*', schema: 'public', table: 'purchases',
        filter: `tenant_id=eq.${tenantId}`,
      }, () => fetchRef.current?.())
      .on('postgres_changes', {
        event: 'INSERT', schema: 'public', table: 'purchase_returns',
        filter: `tenant_id=eq.${tenantId}`,
      }, () => fetchRef.current?.())
      .subscribe();
    return () => { supabase.removeChannel(channel); };
  }, [tenantId]);

  // Does this database store purchase tax (20261201)? Probed once per shop.
  // Only a definite yes sends the tax parameters; production without the
  // migration, or a probe that could not finish, saves exactly as before.
  const [taxColumns, setTaxColumns] = useState(null);
  // null: not answered, or no answer came. askGst asks both questions again; an answer
  // already had is kept when the new try gets none. With no network, a yes
  // this device remembers for the shop counts; while the server is only slow, nothing does.
  const [gstAsks, setGstAsks] = useState(0);
  const askGst = useCallback(() => setGstAsks((n) => n + 1), []);
  useEffect(() => {
    if (!tenantId) return undefined;
    let live = true;
    (async () => {
      const fromMemory = async () => { if (await noNetwork() && live) setTaxColumns((had) => had ?? rememberedYes(tenantId, 'tax_rate')); };
      if (noConnection()) fromMemory();
      try {
        const { error: probeErr } = await supabase.from('purchases').select('tax_rate', { head: true }).limit(1);
        const said = taxColumnsFromProbe(probeErr);
        rememberAnswer(tenantId, 'tax_rate', said);
        if (live) setTaxColumns((had) => said ?? had);
        if (said === null && couldNotLeave(probeErr)) fromMemory();
      } catch (e) {
        console.error('[purchases] could not ask whether purchase GST is kept:', e);
        if (couldNotLeave(e)) fromMemory();
      }
    })();
    return () => { live = false; };
  }, [tenantId, gstAsks]);

  // Does the server keep bill totals with GST (20270163)? Until a definite
  // yes the form builds the old call (typed amount, no round off, no basis):
  // an older server would cost stock at the with-GST total.
  const [billGst, setBillGst] = useState(null);
  useEffect(() => {
    if (!tenantId) return undefined;
    let live = true;
    (async () => {
      const fromMemory = async () => { if (await noNetwork() && live) setBillGst((had) => had ?? rememberedYes(tenantId, 'prices_include_gst')); };
      if (noConnection()) fromMemory();
      try {
        const { error: probeErr } = await supabase.from('purchases').select('prices_include_gst', { head: true }).limit(1);
        const said = serverHasBillGst(probeErr);
        rememberAnswer(tenantId, 'prices_include_gst', said);
        if (live) setBillGst((had) => said ?? had);
        if (said === null && couldNotLeave(probeErr)) fromMemory();
      } catch (e) {
        console.error('[purchases] could not ask whether bill totals hold GST:', e);
        if (couldNotLeave(e)) fromMemory();
      }
    })();
    return () => { live = false; };
  }, [tenantId, gstAsks]);

  // The bill keys 20270163 reads, only once the server has them.
  const gatedBillGst = (g = {}) => {
    if (billGst !== true || !g) return {};
    const out = {};
    if (typeof g.p_prices_include_gst === 'boolean') out.p_prices_include_gst = g.p_prices_include_gst;
    if (Number(g.p_round_off)) out.p_round_off = Number(g.p_round_off);
    return out;
  };

  const add = async (purchase) => {
    const taxParams = gatedPurchaseTaxParams(taxColumns, purchase.taxParams);
    const billParams = gatedBillGst(purchase.billGst);
    const rpcParams = {
      p_id: purchase.id,
      p_product_id: purchase.linked_product_id,
      p_quantity: purchase.quantity,
      p_total_amount: purchase.total_amount,
      p_supplier_id: purchase.supplier_id || purchase.supplier_name,
      p_payment_type: purchase.payment_type,
      p_date: purchase.date,
      p_notes: purchase.notes,
      p_user_id: purchase.userId,
      p_location_id: purchase.locationId || null,
      p_tenant_id: tenantId,
      // Supplier's bill/invoice number — needed for invoice-level GSTR-2B match.
      p_bill_no: purchase.bill_no || null,
      // Part payment: money down with the rest on credit. Undefined when the
      // caller says nothing, and process_purchase then falls back to deciding
      // from payment_type exactly as it always did.
      p_paid_amount: purchase.paid_amount ?? null,
      // The line's GST, worked out by computePurchaseLineTax. Empty unless the
      // database has the columns and the line has a rate; ITC eligibility is
      // decided again by the server.
      ...taxParams,
      // With GST bills (20270163): how the prices were typed, and the round
      // off on the one line that carries it. Its total_amount includes it.
      ...billParams,
    };
    // The row shown in lists while the purchase waits in the queue.
    const showQueued = async () => {
      const cachedRow = waitingPurchaseRow(rpcParams, {
        supplier: { id: purchase.supplier_id, name: purchase.supplier_name }, createdAt: new Date().toISOString(),
      });
      await upsertCachedRow('purchases', cachedRow);
      waiting.current = new Map([[cachedRow.id, cachedRow], ...waiting.current]);
      if (withWaiting) { sayUnsent(); if (!isElectron()) addToQueue(cachedRow); }
      setData(prev => normalizeNumericRows([cachedRow, ...prev], PURCHASE_NUMERIC));
      return { success: true, queued: true };
    };
    const rpc = { table: 'process_purchase', type: 'rpc', payload: rpcParams };
    // A duplicate is a bill of its own, but the server may put a purchase without a
    // number on another one. When it waits here, the bill it belongs to waits behind it.
    const op = purchase.ownBill
      ? [rpc, { table: 'purchases', type: 'update', payload: { id: purchase.id, bill_id: purchase.id } }]
      : rpc;

    // Desktop offline-first: queue the RPC immediately, never wait on network.
    // Local write failed: offline -> "Not saved"; online -> the server below.
    if (isElectron()) {
      const q = await queueFirst(op, `addPurchase ${purchase.id}`);
      if (q.stop) return q.stop;
      if (q.queued) return showQueued();
    }

    const { error: rpcError } = await restRpc('process_purchase', rpcParams);

    // The server said yes: the save is done. The list re-read that follows is
    // NOT waited on. On 7 Dec (DEV click-through) the re-read after a
    // committed process_purchase never left the browser (edge logs: no GET
    // until the page was reloaded 55 s later), and the dialog sat on
    // "Saving..." because this line awaited it with no limit. supabase-js
    // reads wait for the auth session before their fetch starts, so the 30 s
    // fetch abort does not cover that wait. Bounded and logged; the store's
    // own retry and realtime bring the row in when the read does land.
    if (!rpcError) {
      withTimeLimit(fetchPurchases(), WRITE_TIME_LIMIT_MS).catch((err) => {
        console.warn('[purchases] list re-read after a saved purchase did not finish:', err?.message || err);
      });
      return { success: true };
    }

    // Server unreachable: queue for replay when possible; if not, the
    // transport error goes back as is (the server may have committed it).
    if (isOfflineError(rpcError) && await queueAfterTransportFailure(op, `addPurchase ${purchase.id}`)) {
      return showQueued();
    }
    return { error: rpcError };
  };

  // "Add GSTIN" on the purchase form (board 02). Saved on the supplier for
  // every later bill; bills already saved keep what they were saved with.
  // expectRow: a PATCH that matched nothing (RLS, wrong shop) is an error.
  const setSupplierGstin = async (supplierId, gstin) => {
    if (!supplierId) return { error: new Error('No supplier to save the GSTIN on') };
    const { error } = await restUpdate('suppliers', { gstin }, { id: supplierId, tenant_id: tenantId }, { expectRow: true });
    if (error) return { error };
    setSuppliers((prev) => prev.map((x) => (x.id === supplierId ? { ...x, gstin } : x)));
    return { error: null };
  };

  const update = async (id, updates) => {
    const { error } = await restUpdate('purchases', updates, { id, tenant_id: tenantId });
    if (!error) await fetchPurchases();
    return { error };
  };

  // Edit a purchase in one transaction.
  //
  // This was five sequential calls — update the row, recost the batches,
  // resync the batch, adjust stock, reconcile the money — each able to fail on
  // its own. A failure partway left the row already changed while the batch,
  // stock or ledger still held the old values: a half-applied edit that only a
  // second save would clear. The RPC does all five inside one transaction, so
  // an edit either lands completely or not at all.
  //
  // It reads the pre-edit values itself, so the caller no longer has to
  // snapshot them.
  const editPurchase = async ({ id, productId, supplierId, quantity, totalAmount,
                                unitCost, paymentType, date, notes, userId, accountId }) => {
    const { error } = await restRpc('edit_purchase', {
      p_purchase_id:  id,
      p_tenant_id:    tenantId,
      p_product_id:   productId,
      p_supplier_id:  supplierId,
      p_quantity:     Number(quantity),
      p_total_amount: Number(totalAmount),
      p_unit_cost:    Number(unitCost) || 0,
      p_payment_type: paymentType,
      p_date:         date,
      p_notes:        notes || null,
      p_user_id:      userId,
      p_account_id:   accountId || null,
    });
    if (!error) await fetchPurchases();
    return { error };
  };

  /**
   * Edit a whole bill — the shared header on every line, plus each line — in one
   * transaction.
   *
   * A bill is several `purchases` rows, and date / supplier / payment type are
   * shared by definition. Applying them line by line is N transactions: a
   * failure halfway leaves a bill dated two different days, split across two
   * suppliers, with the balance moved for some lines and not others. Before
   * `bill_id` existed it was worse — changing a date on one line silently moved
   * that line out of the bill, which is why the bill-level menu was disabled
   * instead of made to work.
   *
   * The RPC refuses a partial payload: every line of the bill must be sent, or
   * none of it.
   */
  const editPurchaseBill = async ({ billId, supplierId, paymentType, date, billNo,
                                    lines, userId, accountId }) => {
    const { error } = await restRpc('edit_purchase_bill', {
      p_tenant_id:    tenantId,
      p_bill_id:      billId,
      p_supplier_id:  supplierId,
      p_payment_type: paymentType,
      p_date:         date,
      p_bill_no:      billNo || null,
      p_lines:        (lines || []).map(l => ({
        id:           l.id,
        product_id:   l.linked_product_id,
        quantity:     Number(l.quantity) || 0,
        total_amount: Number(l.total_amount) || 0,
        unit_cost:    l.unit_cost != null && l.unit_cost !== '' ? Number(l.unit_cost) : null,
        notes:        l.notes || null,
        // The line's tax, as edit_purchase_bill reads it from the line. Sent
        // only when the database stores it and the line has a rate; a line
        // without one keeps whatever tax it was saved with.
        ...gatedLineTaxKeys(taxColumns, l.taxParams),
        // 20270163: the bill's price choice on every line (a line saved with
        // one is refused without it), and the round off on one line.
        ...(billGst === true && typeof l.prices_include_gst === 'boolean' ? { prices_include_gst: l.prices_include_gst } : {}),
        ...(billGst === true && l.round_off != null && l.round_off !== '' ? { round_off: Number(l.round_off) } : {}),
      })),
      p_user_id:      userId || null,
      p_account_id:   accountId || null,
    });
    if (!error) await fetchPurchases();
    return { error };
  };

  // Delete a purchase bill (or one line of it) on the server: delete_purchase
  // (20270136) takes the stock back out, closes the batch, takes back from
  // the supplier's balance what the bill still added, and withdraws the
  // bill's own cash entries and journal -- or refuses in plain words (a
  // supplier payment or return against it, goods already sold, not enough
  // stock left, no Purchases edit right). An id the server does not know
  // answers { not_found: true }: gone already (another device), so the list
  // is refreshed and the dialog says so. This used to be a bare
  // deleted_at from the browser that left the stock and the balance behind.
  // Money record: needs the server, no offline queue. A stall reads as
  // "could not confirm", never as not deleted.
  const remove = async (id, { wholeBill = true } = {}) => {
    if (moneyGate.held) return heldResult(moneyGate);
    if (!id) return { success: false, error: new Error('No purchase id to delete') };
    try {
      const { data, error } = await withTimeLimit(supabase.rpc('delete_purchase', {
        p_tenant_id: tenantId, p_purchase_id: id, p_whole_bill: wholeBill,
      }));
      if (error) {
        console.error('[purchases] delete_purchase refused:', error);
        return { success: false, error };
      }
      fetchPurchases();   // not awaited: the dialog closes on the server's yes
      if (data?.not_found) {
        return { success: false, notFound: true, data,
                 error: new Error('This purchase is no longer on the list. It may have been deleted on another device.') };
      }
      return { success: true, error: null, data };
    } catch (err) {
      console.error('[purchases] delete_purchase failed:', err);
      return { success: false, error: err };
    }
  };

  // PENDING → ORDERED → RECEIVED → (CANCELLED)
  const updateStatus = async (id, status) => {
    const allowed = ['PENDING', 'ORDERED', 'RECEIVED', 'CANCELLED'];
    if (!allowed.includes(status)) return { error: new Error('Invalid status') };
    const { error } = await restUpdate('purchases', { status }, { id, tenant_id: tenantId });
    if (!error) await fetchPurchases();
    return { error };
  };

  const addReturn = async (ret) => {
    const { data: rpcData, error: rpcErr } = await restRpc('process_purchase_return', {
      p_id:            ret.id,
      p_tenant_id:     tenantId,
      p_purchase_id:   ret.purchase_id,
      p_supplier_id:   ret.supplier_id || null,
      p_supplier_name: ret.supplier_name || null,
      p_product_id:    ret.product_id,
      p_product_name:  ret.product_name || null,
      p_quantity:      ret.quantity,
      p_unit_price:    ret.unit_price || null,
      p_total_amount:  ret.total_amount,
      p_reason:        ret.reason || null,
      p_date:          ret.date,
      p_location_id:   ret.location_id || null,
    });
    if (rpcErr) console.error('[addReturn] rpc error:', rpcErr);
    if (rpcErr) return { error: rpcErr };
    await fetchPurchases();
    return { success: true };
  };

  // `id` is the attempt id: the Pay dialog makes one when it opens and passes
  // the same one on every retry, and settle_supplier_payment pays once per id.
  // Callers that pass none get a fresh id, as before.
  // No payment starts while another one for the same bill is on its way, from whatever screen
  // (lib/paymentOnTheWay). The bill is let go once the list is read again.
  // `by`: the caller holds the bill itself, for all the payments of one press.
  const mine = useRef(new Set());
  const oneAtATime = async ({ by, ...want }, send) => {
    if (by) { mine.current.add(by); return send(); }
    const own = {};
    const letGo = await holdForPayment({ ...want, by: own });
    if (!letGo) return metOnTheWay();
    mine.current.add(own);
    try { return await send(); } finally { letGo(); }
  };
  // A payment sent from a page that was left has ended: this list may be older than it.
  const readList = useRef(fetchPurchases);
  useEffect(() => { readList.current = fetchPurchases; });
  useEffect(() => onPaymentOnTheWay((ended) => { if (ended && !mine.current.has(ended.by)) readList.current(); }), []);

  // Refused, or no answer: another device may have changed what is owed, so the list is read again.
  const failed = (res) => {
    fetchPurchases().catch((err) => console.error('[purchases] the list could not be read again:', err));
    return res;
  };

  // Desktop: a payment made here is not on the lists until it was sent and read back. What there is of them is read from
  // the device at this moment (another tab may have added one), and no more is paid than what is left without them.
  // An answer: nothing is sent.
  const meetWaiting = async ({ supplierId, purchaseId = null, amount }) => {
    if (!isElectron()) return null;
    let waits;
    try {
      waits = await readWaitingPayments();
    } catch (err) {
      console.error('[purchases] the payments that wait to be sent could not be read:', err);
      return notSent('what this computer has already paid could not be read, so this could be paid twice. Restart the app and try again');
    }
    const supplier = suppliers.find((s) => s.id === supplierId);
    const to = supplier?.name || 'this supplier';
    const refused = refusedInTheWay(waits, { supplierId, purchaseIds: purchaseId ? [purchaseId] : null });
    if (refused) return notSent(inTheWayWords(refused, to));
    const unseen = notReadBack(waits, { supplierId, purchaseId });
    if (unseen) {
      fetchPurchases().catch((err) => console.error('[purchases] the list could not be read again:', err));
      return notSent(`the payment of ${formatCurrency(unseen.amount)} to ${to} was just sent, and this computer has not read it back from the server yet. The list is being read again: look at what is due, then pay`);
    }
    let why = null;
    if (purchaseId) {
      const row = data.find((r) => r.id === purchaseId);
      if (row) why = moreThanLeft({ amount, due: dueOf(row), waits: waitingByLine(data, waits, supplierPayments).get(purchaseId), to });
    } else if (supplier) {
      const { closing } = supplierLedgerFor(supplier, { purchases: data, purchaseReturns, supplierPayments }, sharedNames(suppliers));
      why = moreThanLeft({ amount, due: owedFromClosing(closing).owed, waits: waitingForSupplier(waits, supplierId), to });
    }
    return why ? notSent(why) : null;
  };

  // Desktop: noted on the device, then queued. The note stays until the server is seen to have the payment.
  const queueNoted = async (table, payload, label) => {
    try {
      await writeNote(noteOf(table, payload));
    } catch (err) {
      console.error('[purchases] a supplier payment could not be noted on this computer:', err);
      return { stop: notSent('this computer could not store the payment. Free some space or restart the app, then try again') };
    }
    const q = await queueFirst({ table, type: 'rpc', payload }, label);
    // Queued already, or not at all: a note that fails now is put right when the queue is read next.
    await (q.queued ? changeNote(payload.p_id, { queued: true }) : forgetNote(payload.p_id))
      .catch((err) => console.error('[purchases] the note of a supplier payment could not be changed:', err));
    return q;
  };

  const paySupplier = async ({ by, ...p }) => oneAtATime({ by, suppliers: [p.supplierId] }, () => sendSupplierPayment(p));
  const sendSupplierPayment = async ({ id: attemptId, supplierId, amount, method = 'CASH', date, referenceNo, note }) => {
    if (moneyGate.held) return heldResult(moneyGate);
    if (!supplierId)                  return { error: new Error('supplierId required') };
    if (!(Number(amount) > 0))        return { error: new Error('amount must be positive') };
    const met = await meetWaiting({ supplierId, amount: Number(amount) });
    if (met) return met;
    const id = attemptId || newSupplierPaymentId();
    const params = {
      p_id:           id,
      p_tenant_id:    tenantId,
      p_supplier_id:  supplierId,
      p_amount:       Number(amount),
      p_method:       method,
      p_date:         date || todayISOInAppTZ(),
      p_reference_no: referenceNo || null,
      p_note:         note || null,
    };
    // Desktop offline-first: queue the RPC.
    if (isElectron()) {
      const q = await queueNoted('settle_supplier_payment', params, 'paySupplier');
      if (q.stop) return { ...q.stop, id };
      if (q.queued) {
        fetchPurchases();
        return { success: true, id, queued: true };
      }
    }
    const { error } = await restRpc('settle_supplier_payment', params);
    if (error) return failed({ error });
    await fetchPurchases();
    return { success: true, id };
  };

  // Pay a specific purchase (order). Links the payment + bumps paid_amount.
  // `seenPaid`: what the person was shown as paid on the line. More is paid by now: nothing is sent.
  const payPurchase = async ({ by, seenPaid = null, ...p }) => oneAtATime({ by, lines: [p.purchaseId], suppliers: [p.supplierId] }, async () => {
    const now = seenPaid === null || moneyGate.held ? null : await paidOnServer([{ id: p.purchaseId }]);
    const paid = now && sumPaid(now);
    if (now && differs(paid, seenPaid)) {
      await fetchPurchases();
      return notSent(`${formatCurrency(paid)} is paid on it now. It was ${formatCurrency(seenPaid)} when you opened this. Look at what is still due first`, { paid });
    }
    return sendPurchasePayment(p);
  });
  const sendPurchasePayment = async ({ supplierId, purchaseId, amount, method = 'CASH', date, referenceNo, note, attemptId, paymentId }) => {
    if (moneyGate.held) return heldResult(moneyGate);
    if (!supplierId || !purchaseId)   return { error: new Error('supplierId + purchaseId required') };
    if (!(Number(amount) > 0))        return { error: new Error('amount must be positive') };
    const met = await meetWaiting({ supplierId, purchaseId, amount: Number(amount) });
    if (met) return met;
    // Not SUPP-<time>-<n>: an id ending in -<digits> reads as a slice of
    // SUPP-<time>, and two bill payments in one millisecond (offline queue, a
    // multi-line pay loop) used to be deleted together.
    const id = attemptId || paymentId || newSupplierPaymentId();   // paymentId: noted on the device before this call (usePayCheck)
    const params = {
      p_id: id, p_tenant_id: tenantId, p_supplier_id: supplierId, p_purchase_id: purchaseId,
      p_amount: Number(amount), p_method: method,
      p_date: date || todayISOInAppTZ(),
      p_reference_no: referenceNo || null, p_note: note || null,
    };
    // Desktop offline-first: queue the RPC.
    if (isElectron()) {
      const q = await queueNoted('settle_purchase_payment', params, 'payPurchase');
      if (q.stop) return { ...q.stop, id };
      if (q.queued) {
        fetchPurchases();
        return { success: true, id, queued: true };
      }
    }
    const { error } = await restRpc('settle_purchase_payment', params);
    if (error) {
      // A caller with its own id sends it again and looks it up itself (payRest).
      const there = attemptId ? { error } : await lookUpFailedPayment(error, { client: supabase, id, purchaseId });
      if (there.error) return { error: there.error, id };
      await fetchPurchases();
      return { success: true, id, found: true };   // not a plain yes: the Purchases page makes sure the list shows it
    }
    await fetchPurchases();
    return { success: true, id };
  };

  /**
   * Apply a purchase return against the supplier's open bills.
   *
   * Deliberately manual. A credit note is a claim on the supplier, not a
   * reduction of a payable: say a supplier gives a Rs 1,000 note against a cash
   * bill already paid in full. Whether it offsets the next bill or comes back
   * as cash is a conversation with them. Nothing nets automatically.
   *
   * No money moves — the RPC books it as a CREDIT_NOTE payment row, which
   * raises the bill's paid_amount without touching any cash or bank account.
   */
  // Reversing a payment is money logic, so it runs in one statement on the
  // server: the receipt goes, the bill gets its debt back, and the supplier
  // balance rises by the same amount. Doing it here would be three writes with
  // no transaction, and a failure halfway leaves a bill part-settled against a
  // balance that matches nothing.
  // `paymentId` is the exact row id the button was on; the server decides which
  // other rows belong to the same handover (never by prefix alone).
  const deleteSupplierPayment = async (paymentId) => {
    if (moneyGate.held) return heldResult(moneyGate);
    if (!paymentId) return { success: false, error: new Error('No payment id to delete') };
    const { data, error } = withStatus(await supabase.rpc('delete_supplier_payment', {
      p_tenant_id: tenantId,
      p_payment_id: paymentId,
    }));
    if (error) {
      console.error('deleteSupplierPayment error:', error);
      return failed({ success: false, error });
    }
    await fetchPurchases();
    return { success: true, reversed: Number(data) || 0 };
  };

  // Edit is reverse-then-reapply on the server, so the new amount is allocated
  // across open bills by the same FIFO rule that placed the original.
  // The reference and note the caller does not pass are kept as they are
  // (lib/editSupplierPayment): the server does not carry them over itself.
  const editSupplierPayment = async (paymentId, opts = {}) => {
    if (moneyGate.held) return heldResult(moneyGate);
    const res = await editSupplierPaymentKeepingDetails(supabase, tenantId, paymentId, opts);
    if (!res.success) return failed(res);
    await fetchPurchases();
    return res;
  };

  const offsetCreditNote = async (returnId) => {
    if (moneyGate.held) return heldResult(moneyGate);
    if (!returnId) return { error: new Error('returnId required') };
    const { data: applied, error } = await restRpc('offset_supplier_credit_note', {
      p_tenant_id: tenantId, p_return_id: returnId,
    });
    if (error) return failed({ error });
    await fetchPurchases();
    return { success: true, applied: Number(applied) || 0 };
  };

  const current = loadedFor === tenantId;
  return {
    data: current ? data : EMPTY,
    purchases: current ? data : EMPTY,
    purchaseReturns: current ? purchaseReturns : EMPTY,
    supplierPayments: current ? supplierPayments : EMPTY,
    suppliers: current ? suppliers : EMPTY,
    unsent,
    waitingPayments: current ? waitingPayments : EMPTY,
    takeBackPayment,
    freshness,
    moneyHold: moneyGate,
    loading,
    error,
    refetch: fetchPurchases,
    add,
    update,
    editPurchase,
    editPurchaseBill,
    updateStatus,
    remove,
    addReturn,
    paySupplier,
    payPurchase,
    offsetCreditNote, deleteSupplierPayment, editSupplierPayment,
    // true only when the database stores purchase tax (see the probe above)
    taxColumns,
    billGst,
    askGst,
    setSupplierGstin };
};
