import { useState, useEffect, useCallback, useRef } from 'react';
import { supabase, restInsert, restUpdate, restRpc } from '../lib/supabase';
import { useAuth } from '../context/AuthContext';
import { normalizeNumericRows } from '../lib/numeric';
import { fetchWithCache, queueFirst, queueAfterTransportFailure, upsertCachedRow, upsertCachedRows, removeCachedRows, isOfflineError, readCacheThenRevalidate, isElectron } from '../lib/offline/hookAdapter';
import { readBackInto, byName } from '../lib/recordMerge';
import { fetchAllPages } from '../lib/fetchAllPages';
import { generateUUID } from '../lib/utils';
import { caseRow, NAME_FIELDS } from '../lib/shopTextStyle';
import { useFreshness, useReadOwner } from './useFreshness';
import { holdGate, heldResult, CLIENT_PAYMENT_PEOPLE_KEYS } from '../lib/moneyGate';
import { withTimeLimit } from '../lib/writeOutcome';

const EMPTY = Object.freeze([]);
const alive = (r) => !r.deleted_at;

const DEFAULT_PERMISSIONS = {
  dashboard: { view: false, edit: false },
  inventory: { view: false, edit: false },
  sales:     { view: false, edit: false },
  purchases: { view: false, edit: false },
  expenses:  { view: false, edit: false },
  clients:   { view: false, edit: false },
  suppliers: { view: false, edit: false },
  vehicles:  { view: false, edit: false },
  reports:   { view: false, edit: false },
  payroll:   { view: false, edit: false },
  users:     { view: false, edit: false },
  settings:  { view: false, edit: false },
  daybook:   { view: false, edit: false },
};

const CLIENT_NUMERIC = ['outstanding_balance', 'credit_limit', 'credit_days'];
const SUPPLIER_NUMERIC = ['balance', 'outstanding_balance'];
const EMPLOYEE_NUMERIC = ['dailyRate', 'monthlySalary', 'balance'];

// `suppliers: false` skips the suppliers read for a screen that never shows
// them (the web Dashboard: You owe comes from the server). Default: read.
export const usePeople = (tenantId, { suppliers: withSuppliers = true } = {}) => {
  const { currentUser } = useAuth();
  const [clients, setClients] = useState([]);
  const [suppliers, setSuppliers] = useState([]);
  const [employees, setEmployees] = useState([]);
  const [users, setUsers] = useState([]);
  const [loading, setLoading] = useState(true);
  const [error, setError] = useState(null);
  const initialLoadDone = useRef(false);
  const fetchRef = useRef(null);
  // Whose rows these are; empty lists until the current shop's land.
  const [loadedFor, setLoadedFor] = useState(null);
  const tenantRef = useRef(tenantId);
  tenantRef.current = tenantId;
  const owner = useReadOwner();
  const peopleKeys = withSuppliers ? ['clients', 'suppliers', 'employees', 'users'] : ['clients', 'employees', 'users'];
  const freshness = useFreshness(tenantId, peopleKeys);
  // A client payment starts from the client's balance only: a failed re-check
  // of staff or users must not hold it (lib/moneyGate CLIENT_PAYMENT_PEOPLE_KEYS).
  const paymentFreshness = useFreshness(tenantId, CLIENT_PAYMENT_PEOPLE_KEYS);

  const fetchPeopleData = useCallback(async (opts) => {
    if (!tenantId) {
      setLoading(false);
      return;
    }
    const reuse = opts?.reuse === true;
    const mine = (fn) => (rows) => { if (tenantRef.current === tenantId) fn(rows); };
    const shared = (key) => ({ key, tenantId, reuse, owner, delta: { client: supabase, keep: alive, compare: byName } });
    try {
      // Cache-first reads — render immediately from IDB, refresh in background.
      // clients and suppliers are asked EXACTLY as useSales / usePurchases ask
      // them, so on a screen mounting both the two reads share one request
      // (lib/requestShare.js). Keep the queries identical when editing.
      const [cliCached, supCached, empCached, userCached] = await Promise.all([
        readCacheThenRevalidate(
          'clients',
          () => fetchAllPages(() => supabase.from('clients').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'clients' }),
          mine((rows) => setClients(normalizeNumericRows(rows, CLIENT_NUMERIC))),
          shared('clients'),
        ),
        withSuppliers
          ? readCacheThenRevalidate(
            'suppliers',
            () => fetchAllPages(() => supabase.from('suppliers').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'suppliers' }),
            mine((rows) => setSuppliers(normalizeNumericRows(rows, SUPPLIER_NUMERIC))),
            shared('suppliers'),
          )
          : Promise.resolve([]),
        readCacheThenRevalidate(
          'employees',
          () => fetchAllPages(() => supabase.from('employees').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'employees' }),
          mine((rows) => setEmployees(normalizeNumericRows(rows, EMPLOYEE_NUMERIC))),
          shared('employees'),
        ),
        readCacheThenRevalidate(
          'users',
          () => fetchAllPages(() => supabase.from('users').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'users' }),
          mine((rows) => setUsers(rows)),
          shared('users'),
        ),
      ]);

      if (tenantRef.current !== tenantId) return;   // the shop changed meanwhile
      setLoadedFor(tenantId);
      setClients(normalizeNumericRows(cliCached, CLIENT_NUMERIC));
      setSuppliers(normalizeNumericRows(supCached, SUPPLIER_NUMERIC));
      setEmployees(normalizeNumericRows(empCached, EMPLOYEE_NUMERIC));
      setUsers(userCached);
    } catch (err) {
      console.error("usePeople Fetch Error:", err);
      setError(err.message);
    } finally {
      setLoading(false);
      initialLoadDone.current = true;
    }
  }, [tenantId, withSuppliers, owner]);

  fetchRef.current = fetchPeopleData;

  useEffect(() => {
    initialLoadDone.current = false;
    fetchRef.current?.({ reuse: true });
  }, [tenantId]);

  // Recording, editing or deleting a payment waits while a balance on screen
  // is a saved copy (lib/moneyGate.js). Screens show the hold; this is the backstop.
  const moneyGate = holdGate(freshness);
  // The backstop for recording, editing and deleting a CLIENT payment.
  const paymentGate = holdGate(paymentFreshness);

  // After this hook's own client/supplier save: read back that one row, not
  // clients + suppliers + employees + users. Falls back to the full read.
  const reloadRow = (table, id) => readBackInto({
    client: supabase, table, tenantId, ids: [id],
    setRows: table === 'clients' ? setClients : setSuppliers,
    prepare: (rows) => normalizeNumericRows(rows, table === 'clients' ? CLIENT_NUMERIC : SUPPLIER_NUMERIC),
    compare: byName, cache: { put: upsertCachedRows, remove: removeCachedRows },
    onFail: fetchPeopleData,
  });

  const addSupplier = async (rawSupplier) => {
    const supplier = caseRow(rawSupplier, NAME_FIELDS.suppliers);
    const id = supplier.id || generateUUID();
    const row = { id, ...supplier, tenant_id: tenantId };
    if (isElectron()) {
      const q = await queueFirst({ table: 'suppliers', type: 'insert', payload: row }, 'addSupplier');
      if (q.stop) return q.stop;
      if (q.queued) {
        await upsertCachedRow('suppliers', row);
        setSuppliers(prev => normalizeNumericRows([row, ...prev], SUPPLIER_NUMERIC));
        return { success: true, error: null, queued: true };
      }
    }
    const { error } = await restInsert('suppliers', row);
    if (!error) { await reloadRow('suppliers', id); return { success: true, error: null }; }
    if (isOfflineError(error) && await queueAfterTransportFailure({ table: 'suppliers', type: 'insert', payload: row }, 'addSupplier')) {
      await upsertCachedRow('suppliers', row);
      setSuppliers(prev => normalizeNumericRows([row, ...prev], SUPPLIER_NUMERIC));
      return { success: true, error: null, queued: true };
    }
    return { success: false, error };
  };

  const updateSupplier = async (supplier) => {
    const { id, ...data } = caseRow(supplier, NAME_FIELDS.suppliers);
    if (isElectron()) {
      const q = await queueFirst({ table: 'suppliers', type: 'update', payload: { ...data, id } }, 'updateSupplier');
      if (q.stop) return q.stop;
      if (q.queued) {
        setSuppliers(prev => prev.map(x => x.id === id ? { ...x, ...data } : x));
        return { success: true, error: null, queued: true };
      }
    }
    const { error } = await restUpdate('suppliers', data, { id, tenant_id: tenantId });
    if (!error) await reloadRow('suppliers', id);
    return { success: !error, error };
  };

  const deleteSupplier = async (id) => {
    if (typeof id !== 'string' || !id) {
      const err = new Error(`deleteSupplier expects a supplier id, received ${typeof id}.`);
      console.error('deleteSupplier: bad id', id);
      return { success: false, error: err };
    }
    const deleted_at = new Date().toISOString();
    // Same hole as deleteClient: add and edit queued on desktop, delete did not.
    if (isElectron()) {
      const q = await queueFirst({ table: 'suppliers', type: 'update', payload: { id, deleted_at } }, 'deleteSupplier');
      if (q.stop) return q.stop;
      if (q.queued) {
        await upsertCachedRow('suppliers', { id, deleted_at });
        setSuppliers(prev => prev.filter(x => x.id !== id));
        return { success: true, error: null, queued: true };
      }
    }
    const { error } = await restUpdate('suppliers', { deleted_at }, { id, tenant_id: tenantId }, { expectRow: true });
    if (!error) await reloadRow('suppliers', id);
    return { success: !error, error };
  };

  // Strip unknown columns before insert/update
  // Passes through: client_type, price_tier, credit_days (new B2B fields)
  // ...and the shop's Text style on the name-like columns (lib/shopTextStyle),
  // applied before the insert, the update and the offline queue entry.
  const toClientRow = ({ status, ...rest }) => caseRow(rest, NAME_FIELDS.clients); // 'status' not in DB schema

  /**
   * Returns the new client's `id` alongside success — booking an appointment
   * for a walk-in has to reference the client it just created, and the id is
   * generated here, not by the database.
   */
  const addClient = async (client) => {
    const id = generateUUID();
    const row = { id, ...toClientRow(client), tenant_id: tenantId };
    if (isElectron()) {
      const q = await queueFirst({ table: 'clients', type: 'insert', payload: row }, 'addClient');
      if (q.stop) return q.stop;
      if (q.queued) {
        await upsertCachedRow('clients', row);
        setClients(prev => normalizeNumericRows([row, ...prev], CLIENT_NUMERIC));
        return { success: true, error: null, queued: true, id };
      }
    }
    const { error } = await restInsert('clients', row);
    if (!error) {
      reloadRow('clients', id);
      return { success: true, error: null, id };
    }
    console.error('addClient error:', error);
    if (isOfflineError(error) && await queueAfterTransportFailure({ table: 'clients', type: 'insert', payload: row }, 'addClient')) {
      await upsertCachedRow('clients', row);
      setClients(prev => normalizeNumericRows([row, ...prev], CLIENT_NUMERIC));
      return { success: true, error: null, queued: true, id };
    }
    return { success: false, error };
  };

  const updateClient = async (client) => {
    const { id, ...data } = client;
    if (isElectron()) {
      const payload = { ...toClientRow(data), id };
      const q = await queueFirst({ table: 'clients', type: 'update', payload }, 'updateClient');
      if (q.stop) return q.stop;
      if (q.queued) {
        setClients(prev => prev.map(x => x.id === id ? { ...x, ...payload } : x));
        return { success: true, error: null, queued: true };
      }
    }
    const { error } = await restUpdate('clients', toClientRow(data), { id, tenant_id: tenantId });
    if (error) console.error('updateClient error:', error);
    else reloadRow('clients', id);
    return { success: !error, error };
  };

  const deleteClient = async (id) => {
    // Callers pass an ID. One passed the whole client object, which stringified
    // into the query as id=[object Object] and matched nothing -- a delete that
    // silently did nothing, then reported a confusing permissions error once
    // the write started checking. Refuse the bad shape here so the next caller
    // that gets it wrong finds out immediately.
    if (typeof id !== 'string' || !id) {
      const err = new Error(`deleteClient expects a client id, received ${typeof id}.`);
      console.error('deleteClient: bad id', id);
      return { success: false, error: err };
    }
    const deleted_at = new Date().toISOString();
    // Desktop is offline-first: adding and editing a client already queue, but
    // deleting did not -- it went straight to the network. Off the network the
    // PATCH failed, the caller discarded the error, and the client stayed on
    // screen. That is the SKYTECH report: two duplicates that would not delete.
    if (isElectron()) {
      const q = await queueFirst({ table: 'clients', type: 'update', payload: { id, deleted_at } }, 'deleteClient');
      if (q.stop) return q.stop;
      if (q.queued) {
        await upsertCachedRow('clients', { id, deleted_at });
        setClients(prev => prev.filter(c => c.id !== id));
        return { success: true, error: null, queued: true };
      }
    }
    // expectRow: a PATCH matching nothing answers 204 and would otherwise look
    // like a successful delete.
    const { error } = await restUpdate('clients', { deleted_at }, { id, tenant_id: tenantId }, { expectRow: true });
    if (!error) reloadRow('clients', id);
    return { success: !error, error };
  };

  // ── User management ───────────────────────────────────────────────
  // `onError`, when given, receives the failure instead of a browser alert,
  // so a screen can show the real reason in place. The calls are unchanged.
  const addUser = async (rawUserData, { onError } = {}) => {
    const userData = caseRow(rawUserData, NAME_FIELDS.users);
    const newUser = {
      id: generateUUID(),
      name: userData.name,
      email: userData.email,
      roles: userData.roles || ['STAFF'],
      status: 'ACTIVE',
      permissions: userData.permissions || { ...DEFAULT_PERMISSIONS },
      tenant_id: tenantId,
    };

    if (userData.password) {
      try {
        // Use direct fetch instead of supabase.functions.invoke to avoid
        // potential token-refresh hang in Supabase JS client
        const { data: { session } } = await supabase.auth.getSession();
        const token = session?.access_token || '';
        const fnUrl = `${import.meta.env.VITE_SUPABASE_URL}/functions/v1/dynamic-service`;

        const res = await fetch(fnUrl, {
          method: 'POST',
          headers: {
            'Content-Type': 'application/json',
            'Authorization': `Bearer ${token}`,
            'apikey': import.meta.env.VITE_SUPABASE_ANON_KEY,
          },
          body: JSON.stringify({
            email: userData.email,
            password: userData.password,
            name: userData.name,
            roles: userData.roles || ['STAFF'],
            permissions: userData.permissions || { ...DEFAULT_PERMISSIONS },
            tenant_id: tenantId,
          }),
        });

        const result = await res.json();
        if (!res.ok || result?.error) throw new Error(result?.error || `HTTP ${res.status}`);
        await fetchPeopleData();
        return true;
      } catch (err) {
        console.error('addUser edge fn error:', err?.message || err);
        if (onError) onError(err);
        else alert('Staff creation failed: ' + (err.message || 'Unknown error'));
        return false;
      }
    }

    // No password — insert profile only
    const { error } = await supabase.from('users').upsert(newUser);
    if (error) {
      console.error('addUser insert error:', error);
      if (onError) onError(error);
      else alert('Failed to save staff profile: ' + error.message);
      return false;
    }
    await fetchPeopleData();
    return true;
  };

  const updateUser = async (updatedUser) => {
    // Never allow stripping GLOBAL_ADMIN role via tenant UI
    // It returns what happened now, where it used to return nothing, so a
    // refused save can show its reason. The write itself is unchanged.
    if (updatedUser.roles?.includes('GLOBAL_ADMIN')) {
      return { success: false, error: new Error('A global admin is not changed from here.') };
    }
    const { error } = await supabase
      .from('users')
      .upsert(caseRow(updatedUser, NAME_FIELDS.users));
    if (error) console.error('updateUser error:', error);
    else await fetchPeopleData();
    return { success: !error, error: error || null };
  };

  const deleteUser = async (userId) => {
    if (typeof userId !== 'string' || !userId) {
      return { success: false, error: new Error(`deleteUser expects a user id, received ${typeof userId}.`) };
    }
    // Prevent removal of GLOBAL_ADMIN accounts. It used to return undefined
    // here, so the screen could not tell "refused" from "done".
    const target = users.find(u => u.id === userId);
    if (target?.roles?.includes('GLOBAL_ADMIN')) {
      return { success: false, error: new Error('A global admin cannot be removed from here.') };
    }

    // SOFT delete, where this used to hard-delete the row. 72 client payments
    // carry recorded_by pointing at users; destroying the row leaves every one
    // of them attributed to an id that no longer exists, and there is no way
    // back. Everything else in this app soft-deletes; staff records were the
    // exception for no reason.
    //
    // The list read above now filters deleted_at, and AuthContext refuses a
    // removed profile, so a soft delete actually removes access -- otherwise
    // "removing" someone would only hide them while they kept signing in.
    const deleted_at = new Date().toISOString();
    if (isElectron()) {
      const q = await queueFirst({ table: 'users', type: 'delete', payload: { id: userId } }, 'deleteUser');
      if (q.stop) return q.stop;
      if (q.queued) {
        await upsertCachedRow('users', { id: userId, deleted_at });
        setUsers(prev => prev.filter(u => u.id !== userId));
        return { success: true, error: null, queued: true };
      }
    }
    const { error } = await restUpdate('users', { deleted_at }, { id: userId, tenant_id: tenantId },
      { expectRow: true });
    if (error) console.error('deleteUser error:', error);
    else await fetchPeopleData();
    return { success: !error, error };
  };

  const current = loadedFor === tenantId;
  return {
    clients: current ? clients : EMPTY,
    suppliers: current ? suppliers : EMPTY,
    employees: current ? employees : EMPTY,
    users: current ? users : EMPTY,
    freshness,
    paymentFreshness,
    moneyHold: moneyGate,
    loading,
    error,
    refetch: fetchPeopleData,
    addUser,
    updateUser,
    deleteUser,
    addSupplier,
    updateSupplier,
    deleteSupplier,
    addClient,
    updateClient,
    deleteClient,

    recordClientPayment: async (clientId, amount, date, notes, invoiceIds, paymentMethod = 'CASH') => {
      if (paymentGate.held) return heldResult(paymentGate);
      // Desktop offline-first: queue the server-side settle RPC. It runs at
      // sync time AFTER any queued sale RPCs (outbox is FIFO), so allocation
      // sees the sale that may have just been made offline. The old JS
      // orchestration below would race the unsynced sale and allocate nothing.
      // Local write failed: offline -> "Not saved"; online -> the server
      // path below, exactly as the web runs it.
      let queuedPayment = false;
      if (isElectron()) {
        const payId = generateUUID();
        const q = await queueFirst({
          table: 'settle_client_payment', type: 'rpc',
          payload: {
            p_id: payId, p_tenant_id: tenantId, p_client_id: clientId,
            p_amount: Number(amount), p_date: date, p_method: paymentMethod,
            p_notes: notes || null, p_recorded_by: currentUser?.id || null,
          },
        }, 'recordClientPayment');
        if (q.stop) return q.stop;
        queuedPayment = q.queued;
      }
      if (queuedPayment) {
        // Optimistic: reflect the collection on the client's balance locally —
        // BOTH React state and the IDB cache, otherwise an app reload/offline
        // read serves the stale cached balance and the number "jumps back".
        const cur = clients.find(c => c.id === clientId);
        if (cur) {
          const updated = { ...cur, outstanding_balance: Math.max(0, Number(cur.outstanding_balance || 0) - Number(amount)) };
          await upsertCachedRow('clients', updated);
        }
        setClients(prev => prev.map(c => c.id === clientId
          ? { ...c, outstanding_balance: Math.max(0, Number(c.outstanding_balance || 0) - Number(amount)) }
          : c));
        return { success: true, queued: true };
      }
      try {
        setLoading(true);

        // 1. Allocate payment across selected invoices (or FIFO across all
        //    unpaid/partial credit sales when no invoices are selected).
        //    Always update the linked sale so outstanding stays accurate.
        if (invoiceIds && invoiceIds.length > 0) {
          // Selection may mix real invoices and SALE:-prefixed synthetic rows
          // (part-paid cash sales without an invoice, listed alongside).
          const realInvoiceIds = invoiceIds.filter(x => !String(x).startsWith('SALE:'));
          const saleOnlyIds    = invoiceIds.filter(x => String(x).startsWith('SALE:')).map(x => String(x).slice(5));
          let remaining = amount;

          if (realInvoiceIds.length > 0) {
            const { data: invRows } = await supabase
              .from('invoices')
              .select('id, grand_total, paid_amount, sale_id')
              // Money must never be allocated against a deleted document.
              .is('deleted_at', null)
              .in('id', realInvoiceIds)
              .eq('tenant_id', tenantId);

            for (const inv of (invRows || [])) {
              const alreadyPaid = Number(inv.paid_amount) || 0;
              const owed = Number(inv.grand_total) - alreadyPaid;
              const allocating = Math.min(remaining, owed);
              const newPaid = alreadyPaid + allocating;
              const newStatus = newPaid >= Number(inv.grand_total) ? 'PAID' : 'PARTIAL';
              await restUpdate('invoices', { payment_status: newStatus, paid_amount: newPaid }, { id: inv.id, tenant_id: tenantId });

              // Mirror onto the linked SALE — that's what the outstanding
              // trigger (_trg_sales_recalc_outstanding) reads. Matching by the
              // invoice id never worked (sale ids differ), so the balance never
              // recomputed and drifted. Use sale_id + the cumulative paid.
              if (inv.sale_id) {
                await restUpdate('sales',
                  { paymentStatus: newStatus, paidAmount: newPaid },
                  { id: inv.sale_id, tenant_id: tenantId });
              }
              remaining -= allocating;
              if (remaining <= 0) break;
            }
          }

          // Selected cash sales (no invoice) — allocate the rest directly on
          // the sale rows; the outstanding trigger recomputes from these and
          // the sale-ledger trigger reposts Cash & Bank for the new paid
          // amount. This portion must stay OUT of the client_payments audit
          // row below: the FIFO replay trigger re-allocates the whole
          // client_payments pool across CREDIT sales, so including it would
          // hand the same money to credit sales again (double-count), and
          // the payment-ledger trigger would double-post Cash & Bank.
          let saleAllocated = 0;
          if (saleOnlyIds.length > 0 && remaining > 0) {
            const { data: saleRows } = await supabase
              .from('sales')
              .select('id, "totalAmount", "paidAmount"')
              // Same: a voided sale owes nothing and must not absorb a receipt.
              .is('deleted_at', null)
              .in('id', saleOnlyIds)
              .eq('tenant_id', tenantId);

            for (const sale of (saleRows || [])) {
              const alreadyPaid = Number(sale.paidAmount) || 0;
              const owed = Number(sale.totalAmount) - alreadyPaid;
              if (owed <= 0) continue;
              const allocating = Math.min(remaining, owed);
              const newPaid = alreadyPaid + allocating;
              const newStatus = newPaid >= Number(sale.totalAmount) ? 'PAID' : 'PARTIAL';
              await restUpdate('sales',
                { paymentStatus: newStatus, paidAmount: newPaid, lastPaymentDate: date },
                { id: sale.id, tenant_id: tenantId });
              saleAllocated += allocating;
              remaining -= allocating;
              if (remaining <= 0) break;
            }
          }

          // 2. Audit record — credit/invoice portion only (see note above).
          const auditAmount = Math.max(0, Number(amount) - saleAllocated);
          if (auditAmount > 0) {
            const { error: payErr } = await restInsert('client_payments', {
              id:             generateUUID(),
              tenant_id:      tenantId,
              client_id:      clientId,
              amount:         auditAmount,
              date,
              payment_method: paymentMethod,
              notes:          notes || null,
              recorded_by:    currentUser?.id || null,
            });
            if (payErr) console.warn('Payment audit insert failed:', payErr);
          }

          await fetchPeopleData();
          return { success: true };
        } else {
          // No invoices selected — allocation now lives server-side in the
          // settle_client_payment RPC (FIFO across ALL unpaid/partial sales,
          // credit AND part-paid cash/UPI, oldest first). One implementation
          // for web, desktop outbox and mobile. The RPC also inserts the
          // client_payments audit row, so return directly from this branch.
          const { error: rpcErr } = await restRpc('settle_client_payment', {
            p_id: generateUUID(),
            p_tenant_id: tenantId,
            p_client_id: clientId,
            p_amount: Number(amount),
            p_date: date,
            p_method: paymentMethod,
            p_notes: notes || null,
            p_recorded_by: currentUser?.id || null,
          });
          if (rpcErr) throw new Error(rpcErr.message || 'Settlement failed');
          await fetchPeopleData();
          return { success: true };
        }

        // (Both branches above return; clients.outstanding_balance is always
        // recomputed by DB triggers — never written directly here.)
      } catch (err) {
        console.error('recordClientPayment Error:', err);
        return { success: false, error: err.message };
      } finally {
        setLoading(false);
      }
    },

    // Soft-delete a client payment and recompute all credit sales FIFO so
    // outstanding stays accurate after the reversal.
    // Edits the receipt in place and replays the client's allocations. NOT
    // reverse-and-re-settle: settle_client_payment only writes a receipt row
    // for the part not absorbed by a cash sale, so re-settling could apply the
    // money and leave no record of the receipt.
    editClientPayment: async (paymentId, { amount, method, date, notes } = {}) => {
      if (paymentGate.held) return heldResult(paymentGate);
      // 15 s limit, as the client form: past it the edit is "could not
      // confirm" (it may still commit), never "Not saved".
      let res;
      try {
        res = await withTimeLimit(supabase.rpc('edit_client_payment', {
          p_tenant_id: tenantId,
          p_payment_id: paymentId,
          p_amount: Number(amount),
          p_method: method ?? null,
          p_date: date ?? null,
          p_notes: notes ?? null,
        }));
      } catch (err) {
        console.error('editClientPayment error:', err);
        return { success: false, error: err };
      }
      const { data, error } = res || {};
      if (error) {
        console.error('editClientPayment error:', error);
        return { success: false, error };
      }
      // The server has the edit: the dialog closes now; the people list
      // reloads behind it (its own failure shows on the page's freshness).
      fetchPeopleData();
      return { success: true, amount: Number(data) || 0 };
    },

    deleteClientPayment: async (paymentId) => {
      if (paymentGate.held) return heldResult(paymentGate);
      // Desktop offline-first: queue the same server-side RPC rather than
      // running it here. The outbox is FIFO, so a delete queued after the
      // payment that created it replays in that order and the reversal sees
      // the receipt it is reversing.
      if (isElectron()) {
        const q = await queueFirst({
          table: 'delete_client_payment', type: 'rpc',
          payload: { p_tenant_id: tenantId, p_payment_id: paymentId },
        }, 'deleteClientPayment');
        if (q.stop) return q.stop;
        // Queued is NOT deleted: the page shows the receipt as "Deleting…"
        // and watches this op until the sync sends it (or the server refuses).
        if (q.queued) return { success: true, queued: true, opId: q.opIds?.[0] ?? null };
      }
      // One statement on the server. This used to soft-delete the receipt, then
      // re-read, recompute and write each affected sale in a loop from here --
      // so a failure part-way left the receipt gone and the sales still showing
      // it, with outstanding matching neither.
      try {
        const { data, error } = await withTimeLimit(supabase.rpc('delete_client_payment', {
          p_tenant_id: tenantId,
          p_payment_id: paymentId,
        }));
        if (error) {
          console.error('deleteClientPayment error:', error);
          return { success: false, error };
        }
        fetchPeopleData();   // not awaited: the dialog closes on the server's yes
        return { success: true, reversed: Number(data) || 0 };
      } catch (err) {
        console.error('deleteClientPayment Error:', err);
        // The error itself, so a timeout reads as "could not confirm".
        return { success: false, error: err };
      }
    },
  };
};
