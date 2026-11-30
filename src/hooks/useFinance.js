import { useState, useEffect, useCallback, useRef } from 'react';
import { supabase, restInsert, restUpdate } from '../lib/supabase';
import { fetchAllPages } from '../lib/fetchAllPages';
import { normalizeNumericRows } from '../lib/numeric';
import useRefetchOnFocus from './useRefetchOnFocus';
import { queueFirst, queueAfterTransportFailure, upsertCachedRow, upsertCachedRows, removeCachedRows, isOfflineError, readCacheThenRevalidate, isElectron } from '../lib/offline/hookAdapter';
import { readBackInto, byDateDesc } from '../lib/recordMerge';
import { caseName } from '../lib/shopTextStyle';

const EXPENSE_NUMERIC       = ['amount'];
const DAYBOOK_NUMERIC       = ['opening_balance', 'closing_balance', 'total_sales', 'total_expenses'];
const CLIENT_PAYMENT_NUMERIC = ['amount'];
const PURCHASE_NUMERIC      = ['total_amount', 'paid_amount'];
const SUPPLIER_PAYMENT_NUMERIC = ['amount'];

/**
 * `only`: the lists a screen actually reads, e.g. the Dashboard's
 * ['expenses', 'dayBook']. Lists left out are never requested and stay [].
 * Default: everything, exactly as before.
 *
 * Names: expenses, dayBook, clientPayments, purchases, supplierPayments,
 * recurringTemplates, customCategories.
 */
export const useFinance = (tenantId, { only = null } = {}) => {
  const onlyKey = only ? [...only].sort().join(',') : '';
  const want = (k) => !onlyKey || onlyKey.split(',').includes(k);
  const [expenses,        setExpenses]       = useState([]);
  const [dayBook,         setDayBook]        = useState([]);
  const [clientPayments,  setClientPayments] = useState([]);
  const [purchases,       setPurchases]      = useState([]);
  const [supplierPayments, setSupplierPayments] = useState([]);
  const [recurringTemplates, setRecurringTemplates] = useState([]);
  const [customCategories, setCustomCategories] = useState([]);
  const [loading,         setLoading]        = useState(true);
  const [error,           setError]          = useState(null);
  const initialLoadDone = useRef(false);

  const fetchFinanceData = useCallback(async () => {
    if (!tenantId) { setLoading(false); return; }
    try {
      const skip = Promise.resolve([]);
      const [expCached, dbCached, cpCached, purCached] = await Promise.all([
        !want('expenses') ? skip : readCacheThenRevalidate(
          'expenses',
          () => fetchAllPages(() => supabase.from('expenses').select('*').is('deleted_at', null).eq('tenant_id', tenantId).order('date', { ascending: false }), { label: 'expenses' }),
          (rows) => setExpenses(normalizeNumericRows(rows, EXPENSE_NUMERIC)),
        ),
        !want('dayBook') ? skip : readCacheThenRevalidate(
          'day_book',
          () => supabase.from('day_book').select('*').eq('tenant_id', tenantId).is('deleted_at', null).order('date', { ascending: false }).limit(60),
          (rows) => setDayBook(normalizeNumericRows(rows, DAYBOOK_NUMERIC)),
        ),
        !want('clientPayments') ? skip : readCacheThenRevalidate(
          'client_payments',
          () => fetchAllPages(() => supabase.from('client_payments').select('id, amount, date, payment_method, notes, client_id, created_at').is('deleted_at', null).eq('tenant_id', tenantId).order('date', { ascending: false }), { label: 'client_payments' }),
          (rows) => setClientPayments(normalizeNumericRows(rows, CLIENT_PAYMENT_NUMERIC)),
        ),
        !want('purchases') ? skip : readCacheThenRevalidate(
          'purchases',
          () => fetchAllPages(() => supabase.from('purchases').select('id, total_amount, paid_amount, payment_type, date, supplier_id, created_at').is('deleted_at', null).eq('tenant_id', tenantId).order('date', { ascending: false }), { label: 'purchases (finance)' }),
          (rows) => setPurchases(normalizeNumericRows(rows, PURCHASE_NUMERIC)),
        ),
      ]);

      setExpenses(normalizeNumericRows(expCached, EXPENSE_NUMERIC));
      setDayBook(normalizeNumericRows(dbCached, DAYBOOK_NUMERIC));
      setClientPayments(normalizeNumericRows(cpCached, CLIENT_PAYMENT_NUMERIC));
      setPurchases(normalizeNumericRows(purCached, PURCHASE_NUMERIC));

      // Cache reads done — render immediately, remaining fetches run in background.
      setLoading(false);
      initialLoadDone.current = true;

      // Supplier payments — cache-first so Day Book shows correct cash flows offline.
      if (want('supplierPayments')) readCacheThenRevalidate(
        'supplier_payments',
        () => supabase.from('supplier_payments')
          .select('id, supplier_id, supplier_name, amount, payment_method, date, purchase_id, created_at')
          .eq('tenant_id', tenantId).is('deleted_at', null)
          .order('date', { ascending: false }).limit(500),
        (rows) => setSupplierPayments(normalizeNumericRows(rows, SUPPLIER_PAYMENT_NUMERIC)),
      ).then(cached => setSupplierPayments(normalizeNumericRows(cached, SUPPLIER_PAYMENT_NUMERIC)));

      // Recurring templates + settings: online-only, non-blocking.
      if (want('recurringTemplates')) supabase.from('recurring_expense_templates')
        .select('*').eq('tenant_id', tenantId).is('deleted_at', null)
        .order('created_at', { ascending: false })
        .then(({ data: tpls }) => setRecurringTemplates(normalizeNumericRows(tpls || [], EXPENSE_NUMERIC)));

      if (want('customCategories')) supabase.from('settings').select('value')
        .eq('key', 'expense_categories').eq('tenant_id', tenantId).maybeSingle()
        .then(({ data: catSetting }) => {
          const arr = Array.isArray(catSetting?.value) ? catSetting.value : [];
          setCustomCategories(arr.filter(Boolean));
        });
    } catch (err) {
      console.error('useFinance error:', err);
      setError(err.message);
      setLoading(false);
      initialLoadDone.current = true;
    }
  // eslint-disable-next-line react-hooks/exhaustive-deps -- `want` reads onlyKey
  }, [tenantId, onlyKey]);

  useEffect(() => { initialLoadDone.current = false; fetchFinanceData(); }, [fetchFinanceData]);

  useRefetchOnFocus(fetchFinanceData);

  // After this hook's own expense save: the one row, not the five tables
  // fetchFinanceData reads (expenses, day book, payments, purchases, supplier
  // payments + templates + settings). An expense write touches no other list
  // here. Falls back to the full read if the read-back fails.
  const reloadExpense = (id) => readBackInto({
    client: supabase, table: 'expenses', tenantId, ids: [id],
    setRows: setExpenses, prepare: (rows) => normalizeNumericRows(rows, EXPENSE_NUMERIC),
    compare: byDateDesc, cache: { put: upsertCachedRows, remove: removeCachedRows },
    onFail: fetchFinanceData,
  });

  // Map form fields → DB columns
  const toDbRow = (expense) => ({
    category: expense.category ?? null,
    amount:   expense.amount   ?? null,
    date:     expense.date     ?? null,
    note:     expense.note ?? expense.notes ?? expense.title ?? null,
    // How the expense was paid (CASH/UPI/BANK/CARD). Defaults to CASH so
    // older callers that don't send it stay valid.
    payment_method: (expense.payment_method ?? 'CASH'),
    // GST input-tax-credit capture (optional).
    gst_rate:     expense.gst_rate ?? null,
    gst_amount:   expense.gst_amount ?? 0,
    vendor_gstin: (expense.vendor_gstin ?? null) || null,
    // Store/till this expense was paid from. null = business-wide.
    location_id:  expense.location_id ?? null,
    // Owner drawing / loan repayment / capital — cash out but not a P&L
    // operating expense (excluded from net profit; still hits Cash & Bank).
    exclude_from_pl: expense.exclude_from_pl ?? false,
  });

  const addExpense = async (expense) => {
    const id = crypto.randomUUID();
    const row = { id, ...toDbRow(expense), tenant_id: tenantId };
    // Desktop offline-first: queue + cache immediately.
    if (isElectron()) {
      const q = await queueFirst({ table: 'expenses', type: 'insert', payload: row }, 'addExpense');
      if (q.stop) return q.stop;
      if (q.queued) {
        await upsertCachedRow('expenses', row);
        setExpenses(prev => normalizeNumericRows([row, ...prev], EXPENSE_NUMERIC));
        return { error: null, queued: true };
      }
    }
    const { error } = await restInsert('expenses', row);
    if (!error) { await reloadExpense(id); return { error: null }; }
    if (isOfflineError(error) && await queueAfterTransportFailure({ table: 'expenses', type: 'insert', payload: row }, 'addExpense')) {
      await upsertCachedRow('expenses', row);
      setExpenses(prev => normalizeNumericRows([row, ...prev], EXPENSE_NUMERIC));
      return { error: null, queued: true };
    }
    return { error };
  };

  const updateExpense = async (expense) => {
    const { id, ...data } = expense;
    if (isElectron()) {
      const payload = { ...toDbRow(data), id, tenant_id: tenantId };
      const q = await queueFirst({ table: 'expenses', type: 'update', payload }, 'updateExpense');
      if (q.stop) return q.stop;
      if (q.queued) {
        await upsertCachedRow('expenses', payload);
        setExpenses(prev => normalizeNumericRows(prev.map(e => e.id === id ? { ...e, ...payload } : e), EXPENSE_NUMERIC));
        return { error: null, queued: true };
      }
    }
    const { error } = await restUpdate('expenses', toDbRow(data), { id, tenant_id: tenantId });
    if (!error) await reloadExpense(id);
    return { error };
  };

  const deleteExpense = async (id) => {
    if (isElectron()) {
      const q = await queueFirst({ table: 'expenses', type: 'delete', payload: { id } }, 'deleteExpense');
      if (q.stop) return q.stop;
      if (q.queued) {
        setExpenses(prev => prev.filter(e => e.id !== id));
        return { error: null, queued: true };
      }
    }
    const { error } = await restUpdate('expenses', { deleted_at: new Date().toISOString() }, { id, tenant_id: tenantId });
    if (!error) await reloadExpense(id);
    return { error };
  };

  // ── Custom expense categories ──────────────────────────────────────
  const DEFAULT_CATEGORIES = ['Petrol','Food','Salary','Rent','Utility','Purchase',
                              'Maintenance','Credit Card Payment','Delivery Charge','Other'];

  const saveCategories = async (list) => {
    const clean = Array.from(new Set(list.map(s => (s || '').trim()).filter(Boolean)));
    const { error } = await supabase.from('settings')
      .upsert({ key: 'expense_categories', value: clean, tenant_id: tenantId },
              { onConflict: 'key,tenant_id' });
    if (!error) setCustomCategories(clean);
    return { error };
  };
  // Only the new name takes the shop's Text style; the saved ones are left
  // as they are (no change to old records without the owner's approval).
  const addExpenseCategory    = (name) => saveCategories([...customCategories, caseName(name)]);
  const deleteExpenseCategory = (name) => saveCategories(customCategories.filter(c => c !== name));

  // ── Recurring expense templates ────────────────────────────────────
  const addRecurringTemplate = async (tpl) => {
    const row = {
      id: 'RET-' + (crypto.randomUUID?.() || Date.now().toString(36)),
      tenant_id:      tenantId,
      note:           tpl.note ?? null,
      amount:         tpl.amount,
      category:       tpl.category ?? 'Other',
      payment_method: tpl.payment_method ?? 'CASH',
      frequency:      tpl.frequency === 'DAILY' ? 'DAILY' : 'MONTHLY',
      weekdays:       tpl.weekdays ?? null,
      day_of_month:   Math.min(Math.max(parseInt(tpl.day_of_month, 10) || 1, 1), 28),
      start_date:     tpl.start_date ?? null,
      last_generated: tpl.last_generated ?? null,
      location_id:    tpl.location_id ?? null,
      exclude_from_pl: !!tpl.exclude_from_pl,
      gst_rate:       tpl.gst_rate ?? null,
      gst_amount:     tpl.gst_amount ?? null,
      vendor_gstin:   tpl.vendor_gstin ?? null,
      active:         true,
    };
    const { error } = await supabase.from('recurring_expense_templates').insert(row);
    if (!error) await fetchFinanceData();
    return { error };
  };

  const setRecurringActive = async (id, active) => {
    const { error } = await supabase
      .from('recurring_expense_templates').update({ active })
      .eq('id', id).eq('tenant_id', tenantId);
    if (!error) await fetchFinanceData();
    return { error };
  };

  const deleteRecurringTemplate = async (id) => {
    // Soft delete so historical generated rows keep their back-link.
    const { error } = await supabase
      .from('recurring_expense_templates')
      .update({ deleted_at: new Date().toISOString(), active: false })
      .eq('id', id).eq('tenant_id', tenantId);
    if (!error) await fetchFinanceData();
    return { error };
  };

  // The all-zero UUID is the "All stores" aggregate drawer.
  const ALL_STORES = '00000000-0000-0000-0000-000000000000';

  const updateDayBook = async (record) => {
    const loc = record.location_id || ALL_STORES;
    const existing = dayBook.find(d => d.date === record.date && (d.location_id || ALL_STORES) === loc);
    const payload = {
      id: existing?.id || `DB-${record.date}-${loc.slice(0, 8)}-${tenantId}`.slice(0, 60),
      ...record,
      location_id: loc,
      tenant_id: tenantId,
    };
    const { error } = await supabase
      .from('day_book').upsert(payload, { onConflict: 'tenant_id,date,location_id' });
    if (!error) await fetchFinanceData();
    return { error };
  };

  return {
    expenses, dayBook, clientPayments, purchases, supplierPayments,
    loading, error,
    refetch:          fetchFinanceData,
    addExpense, updateExpense, deleteExpense,
    recurringTemplates,
    addRecurringTemplate, setRecurringActive, deleteRecurringTemplate,
    updateDayBook,
    getDayBookForDate: (date, locationId = ALL_STORES) =>
      dayBook.find(d => d.date === date && (d.location_id || ALL_STORES) === (locationId || ALL_STORES)),
    getPrevDayBook:    (date, locationId = ALL_STORES) => {
      const loc = locationId || ALL_STORES;
      const sorted = [...dayBook]
        .filter(d => (d.location_id || ALL_STORES) === loc)
        .sort((a, b) => b.date.localeCompare(a.date));
      return sorted.find(d => d.date < date) || null;
    },
    // Defaults + any custom categories the tenant added, deduped, with
    // "Other" kept last.
    expenseCategories: (() => {
      const merged = Array.from(new Set([...DEFAULT_CATEGORIES, ...customCategories]));
      return [...merged.filter(c => c !== 'Other'), 'Other'];
    })(),
    customCategories,
    addExpenseCategory, deleteExpenseCategory,
  };
};
