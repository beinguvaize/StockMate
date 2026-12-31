import { useState, useEffect, useCallback, useRef } from 'react';
import { supabase, restInsert, restUpdate, restRpc } from '../lib/supabase';
import { useAuth } from '../context/AuthContext';
import { normalizeNumericRows } from '../lib/numeric';
import { fetchWithCache, queueFirst, queueAfterTransportFailure, upsertCachedRow, upsertCachedRows, removeCachedRows, isOfflineError, readCacheThenRevalidate, isElectron } from '../lib/offline/hookAdapter';
import { classifyWrite, mayHaveCommitted, withStatus } from '../lib/serverReach';
import { readBackInto, mergeRecords, byName } from '../lib/recordMerge';
import { fetchAllPages } from '../lib/fetchAllPages';
import { createLateCopyGuard } from '../lib/lateCopy';
import { generateUUID } from '../lib/utils';
import { caseRow, NAME_FIELDS } from '../lib/shopTextStyle';
import { useFreshness, useReadOwner, focusRefresh } from './useFreshness';
import useRefetchOnFocus from './useRefetchOnFocus';
import { holdGate, heldResult, CLIENT_PAYMENT_PEOPLE_KEYS } from '../lib/moneyGate';
import { withTimeLimit } from '../lib/writeOutcome';
import { pendingPayment, keepPending, clearPending, unsurePayment, checkPayment, amountsTried, RECORD_AGAIN, bookedText } from '../lib/clientPaymentCheck';
import { clientPaymentWay } from '../lib/paidWay';
import { keepSending } from '../lib/unsurePayments';

const EMPTY = Object.freeze([]);
// A balance that could not be read after a payment is asked for again this often.
const BALANCE_RETRY_MS = 20_000;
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
// `employees: true` reads the staff records; a screen that only needs a name
// uses useStaffNames. Default: not read.
export const usePeople = (tenantId, { suppliers: withSuppliers = true, employees: withStaff = false } = {}) => {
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
  const [lateCopy] = useState(() => createLateCopyGuard());
  const peopleKeys = ['clients', ...(withSuppliers ? ['suppliers'] : []), ...(withStaff ? ['employees'] : []), 'users'];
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
    const load = lateCopy.begin();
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
          mine(load.server('clients', (rows) => setClients(normalizeNumericRows(rows, CLIENT_NUMERIC)))),
          shared('clients'),
        ),
        withSuppliers
          ? readCacheThenRevalidate(
            'suppliers',
            () => fetchAllPages(() => supabase.from('suppliers').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'suppliers' }),
            mine(load.server('suppliers', (rows) => setSuppliers(normalizeNumericRows(rows, SUPPLIER_NUMERIC)))),
            shared('suppliers'),
          )
          : Promise.resolve([]),
        withStaff
          ? readCacheThenRevalidate(
            'employees',
            () => fetchAllPages(() => supabase.from('employees').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'employees' }),
            mine(load.server('employees', (rows) => setEmployees(normalizeNumericRows(rows, EMPLOYEE_NUMERIC)))),
            shared('employees'),
          )
          : Promise.resolve([]),
        readCacheThenRevalidate(
          'users',
          () => fetchAllPages(() => supabase.from('users').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('name'), { label: 'users' }),
          mine(load.server('users', (rows) => setUsers(rows))),
          shared('users'),
        ),
      ]);

      if (tenantRef.current !== tenantId) return;   // the shop changed meanwhile
      setLoadedFor(tenantId);
      load.copy('clients', (rows) => setClients(normalizeNumericRows(rows, CLIENT_NUMERIC)))(cliCached);
      load.copy('suppliers', (rows) => setSuppliers(normalizeNumericRows(rows, SUPPLIER_NUMERIC)))(supCached);
      load.copy('employees', (rows) => setEmployees(normalizeNumericRows(rows, EMPLOYEE_NUMERIC)))(empCached);
      load.copy('users', setUsers)(userCached);
    } catch (err) {
      console.error("usePeople Fetch Error:", err);
      setError(err.message);
    } finally {
      setLoading(false);
      initialLoadDone.current = true;
    }
  }, [tenantId, withSuppliers, withStaff, owner, lateCopy]);

  fetchRef.current = fetchPeopleData;

  useEffect(() => {
    initialLoadDone.current = false;
    fetchRef.current?.({ reuse: true });
  }, [tenantId]);

  // Back to the tab after idle, as the other lists do: a collection taken
  // elsewhere moves a client's balance.
  const peopleKeyStr = peopleKeys.join('|');
  const onFocus = useCallback(() => focusRefresh(tenantId, peopleKeyStr.split('|'), fetchPeopleData), [tenantId, peopleKeyStr, fetchPeopleData]);
  useRefetchOnFocus(onFocus);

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

  // After a payment: that client's row, from the server. When the read fails the
  // payment still stands, so the row is asked for again -- every 20 s, when the
  // tab comes back into view and when the connection returns -- until it lands.
  const staleBalances = useRef(new Set());
  const retryTimer = useRef(null);
  const refreshBalance = async (id, { first = false } = {}) => {
    const asked = tenantId;
    const res = await readBackInto({
      client: supabase, table: 'clients', tenantId, ids: [id],
      setRows: (fn) => { if (tenantRef.current === asked) setClients(fn); },
      prepare: (rows) => normalizeNumericRows(rows, CLIENT_NUMERIC),
      compare: byName, cache: { put: upsertCachedRows, remove: removeCachedRows },
    });
    if (tenantRef.current !== asked) return;
    if (res.ok) {
      // The server answers again: the other rows still owed a read, too.
      if (staleBalances.current.delete(id) || first) retryRef.current();
    } else {
      staleBalances.current.add(id);
      clearTimeout(retryTimer.current);
      if (retryTimer.current !== false) retryTimer.current = setTimeout(() => retryRef.current(), BALANCE_RETRY_MS);
    }
  };
  const retryRef = useRef(null);
  retryRef.current = () => { for (const id of [...staleBalances.current]) refreshBalance(id); };
  useEffect(() => {
    retryTimer.current = null;
    const stale = staleBalances.current;
    const again = () => { if (document.visibilityState !== 'hidden') retryRef.current(); };
    document.addEventListener('visibilitychange', again);
    window.addEventListener('online', again);
    return () => {
      document.removeEventListener('visibilitychange', again);
      window.removeEventListener('online', again);
      clearTimeout(retryTimer.current);
      retryTimer.current = false;      // gone: no new timer from a read still out
      stale.clear();
    };
  }, [tenantId]);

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
      // The form's own id when it gives one (one per opened form), so an
      // upsert sent again after an unclear answer rewrites the same row.
      id: userData.id || generateUUID(),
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
    const { error } = withStatus(await supabase.from('users').upsert(newUser));
    if (error) {
      console.error('addUser insert error:', error);
      if (onError) onError(error);
      else alert(mayHaveCommitted(error)
        ? `Couldn't confirm the staff profile was saved (${error.message || 'no answer'}). It may have been: check the staff list before adding again.`
        : 'Failed to save staff profile: ' + error.message);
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
    const { error } = withStatus(await supabase
      .from('users')
      .upsert(caseRow(updatedUser, NAME_FIELDS.users)));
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
      // Looked up now, not when the form opened: another tab may have left a
      // payment to this client in doubt since. Nothing is sent until it is checked.
      const inDoubt = unsurePayment(tenantId, clientId);
      if (inDoubt) return { success: false, error: inDoubt.message, cause: inDoubt };
      // Bills ticked on Collect payment (20270132, p_bills): the server puts
      // the receipt on them first, in this order. Sent only when there are
      // some, so an untargeted call stays the 8-parameter call every server
      // and every installed app knows.
      const ticked = (invoiceIds || []).map(String).filter(Boolean);
      const billsParam = ticked.length ? { p_bills: ticked } : {};
      // Desktop offline-first: queue the server-side settle RPC. It runs at
      // sync time AFTER any queued sale RPCs (outbox is FIFO), so allocation
      // sees the sale that may have just been made offline. The old JS
      // orchestration below would race the unsynced sale and allocate nothing.
      // Local write failed: offline -> "Not saved"; online -> the server
      // path below, exactly as the web runs it.
      let queuedPayment = false;
      // A payment still in doubt keeps its id, so trying again cannot save it
      // twice (lib/clientPaymentCheck).
      const prior = pendingPayment(tenantId, clientId);
      const samePayment = !prior || (prior.amount === Number(amount) && prior.method === paymentMethod && prior.date === date);
      const newId = generateUUID();
      if (isElectron()) {
        // A queued payment gets no answer to read, so another amount never
        // goes under the old id: the server would drop it as a repeat.
        const payId = (samePayment && prior?.id) || newId;
        const q = await queueFirst({
          table: 'settle_client_payment', type: 'rpc',
          payload: {
            p_id: payId, p_tenant_id: tenantId, p_client_id: clientId,
            p_amount: Number(amount), p_date: date, p_method: paymentMethod,
            p_notes: notes || null, p_recorded_by: currentUser?.id || null,
            ...billsParam,
          },
        }, 'recordClientPayment');
        if (q.stop) return q.stop;
        queuedPayment = q.queued;
      }
      if (queuedPayment) {
        if (prior) clearPending(tenantId, clientId, prior.id);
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
      const payId = prior?.id || newId;
      const earlier = amountsTried(prior);
      const sent = { id: payId, amount: Number(amount), method: paymentMethod, date, tried: earlier };
      // Known to every tab from before it leaves until the server has answered.
      const refused = keepSending(tenantId, clientId, sent);
      try {
        setLoading(true);

        // One server call for every collection (20270132): settle_client_payment
        // writes ONE receipt for the whole amount and the server spreads it
        // over the client's open bills, oldest first (what is left is an
        // advance). The browser writes no bill, invoice or receipt row.
        // Ticked bills go to the server as p_bills; the browser no longer
        // writes a bill's or an invoice's paid amount itself.
        const { data: answer, error: rpcErr } = await restRpc('settle_client_payment', {
          p_id: payId,
          p_tenant_id: tenantId,
          p_client_id: clientId,
          p_amount: Number(amount),
          p_date: date,
          p_method: paymentMethod,
          p_notes: notes || null,
          p_recorded_by: currentUser?.id || null,
          ...billsParam,
        });
        if (rpcErr) throw Object.assign(new Error(rpcErr.message || 'Settlement failed'), { cause: rpcErr });
        clearPending(tenantId, clientId, payId);
        // Not held up by a slow read: the payment is in, the row follows.
        await withTimeLimit(refreshBalance(clientId, { first: true }), 2000).catch(() => {});
        // Then everyone else's, not waited for: another device may have taken
        // money from another client since this list was read.
        fetchPeopleData();
        const saved = answer?.duplicate ? Number(answer.payment_row_amount) || 0 : null;
        // The browser itself may send a call twice when the connection is cut. The amount on
        // the server is this one and no earlier try had it: it is this payment, recorded.
        const thisOne = saved === Number(amount) && !earlier.includes(saved);
        if (answer?.duplicate && !thisOne) {
          // The earlier try had saved after all; this one wrote nothing.
          const way = prior && saved ? await clientPaymentWay(payId) : null;   // the first to arrive decided it
          if (saved === Number(amount) && samePayment) return { success: true, duplicate: true, repeatOf: prior ? (way ? { amount: saved, ...way } : saved) : null };
          return {
            success: false, duplicate: true,
            error: saved
              ? `The earlier payment of ${saved} had already been saved, so this one was not recorded. ${RECORD_AGAIN}${bookedText(way)}`
              : 'The earlier payment was saved and has been deleted since, so this one was not recorded. If it is still needed, record it again now.',
          };
        }
        // clients.outstanding_balance is recomputed by DB triggers, never here.
        // `answer`: which bills the server put the money on, and what is left.
        return { success: true, answer };
      } catch (err) {
        console.error('recordClientPayment Error:', err);
        // `error` stays the words other screens print. `cause` is the error
        // itself, with its status and code: a bare 504 has no telling words,
        // and without the status it reads as "Not saved" when it may have saved.
        const cause = err.cause || err;
        if (classifyWrite(cause).maySaved) {
          keepPending(tenantId, clientId, { ...sent, error: cause });
        } else {
          refused();
        }
        return { success: false, error: err.message, cause };
      } finally {
        setLoading(false);
      }
    },

    /** The error of a payment to this client that may have saved, until it is checked. */
    unsurePayment: (clientId) => unsurePayment(tenantId, clientId),

    /** Did it save? Asks the server and waits: see lib/clientPaymentCheck checkPayment. */
    checkClientPayment: async (clientId) => {
      const result = await checkPayment(supabase, tenantId, clientId);
      if (result.row && tenantRef.current === tenantId) {
        const [row] = normalizeNumericRows([result.row], CLIENT_NUMERIC);
        setClients((prev) => mergeRecords(prev, [row], { tenantId, compare: byName }).rows);
        staleBalances.current.delete(clientId);
        try { await upsertCachedRows('clients', [result.row]); }
        catch (err) { console.error('[clients] the balance was read but not kept on this device:', err); }
      }
      if (result.state !== 'failed') fetchPeopleData();   // everyone else's, not waited for
      return result;
    },

    // Soft-delete a client payment and recompute all credit sales FIFO so
    // outstanding stays accurate after the reversal.
    // Edits the receipt in place and replays the client's allocations. NOT
    // reverse-and-re-settle: the receipt keeps its id, and the server re-spreads
    // every receipt over the client's bills, oldest first.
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
