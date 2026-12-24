// Day Book data — date-scoped + narrow columns.
//
// The Day Book shows ONE day. The shared useFinance/useSales hooks fetch the
// last 500 rows of every table (+ big jsonb) and are consumed by many pages, so
// we don't touch them. This hook fetches only the selected day's rows with only
// the columns the ledger needs — server-side filtered (`.eq('date', …)`) so the
// payload is a single day, not 500 rows. The day_book table itself is small and
// fetched in full (needed for opening-balance lookups + previous-day closing).
import { useState, useEffect, useCallback, useRef } from 'react';
import { fetchWithCache } from '../lib/offline/hookAdapter';
import { supabase } from '../lib/supabase';
import useRefetchOnFocus from './useRefetchOnFocus';
import { usePageRead } from './usePageRead';
import { carryAnchor } from '../lib/dayBook';
import { withStatus } from '../lib/serverReach';
import { billIdsToCheck, readVoidedBillIds } from '../lib/voidedBills';

const ALL_STORES = '00000000-0000-0000-0000-000000000000';

// Narrow column lists — only what DayBook's ledger reads.
// updated_at is needed to tell money taken at the counter from money a later
// settlement wrote back onto the sale. Without it the DayBook credits a
// settlement to the day of the sale rather than the day it was received.
const SEL_SALES    = 'id, tenant_id, deleted_at, date, totalAmount, paidAmount, paymentStatus, paymentMethod, location_id, created_at, updated_at, customerInfo, items';
const SEL_EXPENSE  = 'id, tenant_id, deleted_at, date, amount, payment_method, category, note, created_at, location_id';
const SEL_PURCHASE = 'id, tenant_id, deleted_at, date, total_amount, paid_amount, payment_type, created_at';
const SEL_CLIENTPAY = 'id, tenant_id, deleted_at, date, amount, payment_method, notes, created_at';
const SEL_SUPPLIERPAY = 'id, tenant_id, deleted_at, date, amount, payment_method, purchase_id, supplier_name, supplier_id, created_at';
// Sale receipts, by the day the money actually arrived.
// A sale row is dated when the BILL was raised, so money collected later
// against an older bill is not in this day's sales at all — while the sale's
// own day counts the whole paidAmount, later collections included. The ledger
// carries one row per payment event with its own date, so it is the only
// source that answers "what came in today". Restricted to ref_type=SALE:
// client payments reach the drawer through their own table below, and reading
// both would count them twice.
// ref_type is selected because it is FILTERED on: fetchWithCache replays the
// query's filters against cached rows, so a column it filters by but does not
// select silently matches nothing offline (selectFilterAgreement.test.js).
const SEL_SALETXN = 'id, tenant_id, date, direction, amount, mode, ref_type, ref_id, note, location_id';

export function useDayBookData(tenantId, selectedDate, locationId = ALL_STORES) {
  const [sales, setSales]                     = useState([]);
  const [expenses, setExpenses]               = useState([]);
  const [purchases, setPurchases]             = useState([]);
  const [clientPayments, setClientPayments]   = useState([]);
  const [supplierPayments, setSupplierPayments] = useState([]);
  const [saleReceipts, setSaleReceipts]       = useState([]); // ledger rows for sales, by day received
  // Money paid back to customers (cash return and refund): the cash-book
  // rows the refund trigger posts, ref_type CLIENT_REFUND, direction OUT.
  const [clientRefunds, setClientRefunds]     = useState([]);
  const [dayBook, setDayBook]                 = useState([]); // day_book records (for lookups)
  // Voided bills of OTHER days that today's cash rows belong to: a label only.
  // Kept per shop and day, so an answer only ever lands on the day it was asked
  // for: a late one cannot wipe the labels of the day now on screen.
  const [voided, setVoided]                   = useState({});
  // Money rows of the days between the drawer's last count and selectedDate,
  // so a carried opening adds every one of them (not only days with a row).
  const [gap, setGap]                         = useState({});
  const [loading, setLoading]                 = useState(false);
  // The server's reason when a read of the day failed. It used to be dropped
  // (a failed read showed as a day with no transactions); now Refresh now in
  // the top bar can say it.
  const [error, setError]                     = useState(null);
  const bookError = useRef(null);
  const fetchRef = useRef(null);
  const firstLoad = useRef(true);

  // day_book records — one row per day per store, fetched in FULL: History's
  // "All-Time" figures and the carried opening's anchor both need every row.
  // It used to stop at 90 rows, so "All-Time" meant the last 90 records.
  // Paged because PostgREST caps a single response.
  const fetchDayBookRecords = useCallback(async () => {
    if (!tenantId) return [];
    // day_book has a deleted_at and neither read honoured it, so a deleted day
    // stayed in the ledger and went on supplying its opening balance — the
    // delete looked like it worked and changed nothing.
    const PAGE = 1000;
    const all = [];
    bookError.current = null;
    for (let from = 0; ; from += PAGE) {
      const { data, error } = await supabase
        .from('day_book').select('*').eq('tenant_id', tenantId)
        .is('deleted_at', null)
        .order('date', { ascending: false }).range(from, from + PAGE - 1);
      if (error) { console.error('[daybook] day_book read failed', error); bookError.current = error; break; }
      all.push(...(data || []));
      if (!data || data.length < PAGE) break;
    }
    setDayBook(all);
    return all;
  }, [tenantId]);

  const fetchDay = useCallback(async () => {
    if (!tenantId || !selectedDate) { setLoading(false); return; }
    if (firstLoad.current) setLoading(true); // later date-changes refresh silently
    try {
      // Reads go through the offline cache on desktop. Without this the DayBook
      // was blank with no network -- the same gap that showed Cash Balance as
      // zero: writes queued, reads did not.
      //
      // The cache holds whole tables, so the filters the query applied
      // server-side have to be applied again to whatever comes back. Getting
      // this wrong would show another day's takings under today's date.
      // Every SEL_ above must carry tenant_id and deleted_at, because this
      // filters on them. When they were missing the comparison was against
      // undefined, every row was discarded, and the DayBook showed "no
      // transactions" on days that had them -- 7 Aug had 2 sales and 3 supplier
      // payments and rendered empty. Guarded by a test.
      const keep = (test) => (rows) => (rows || []).filter(r =>
        r && r.tenant_id === tenantId && test(String(r.date || '').slice(0, 10)) && !r.deleted_at);
      // account_transactions has no deleted_at (selectFilterAgreement.test.js).
      const keepTxn = (test) => (rows) => (rows || []).filter(r => r && test(String(r.date || '').slice(0, 10)));

      // One read of every money table for the dates `on` picks: `q` narrows
      // the server query, `test` the same range again over cached rows.
      const readRows = async (q, test) => {
        const [sRes, eRes, pRes, cpRes, spRes, stRes, rfRes] = await Promise.all([
          fetchWithCache('sales', () => q(supabase.from('sales').select(SEL_SALES).is('deleted_at', null).eq('tenant_id', tenantId))),
          fetchWithCache('expenses', () => q(supabase.from('expenses').select(SEL_EXPENSE).is('deleted_at', null).eq('tenant_id', tenantId))),
          fetchWithCache('purchases', () => q(supabase.from('purchases').select(SEL_PURCHASE).is('deleted_at', null).eq('tenant_id', tenantId))),
          fetchWithCache('client_payments', () => q(supabase.from('client_payments').select(SEL_CLIENTPAY).is('deleted_at', null).eq('tenant_id', tenantId))),
          fetchWithCache('supplier_payments', () => q(supabase.from('supplier_payments').select(SEL_SUPPLIERPAY).eq('tenant_id', tenantId).is('deleted_at', null))),
          fetchWithCache('account_transactions', () => q(supabase.from('account_transactions').select(SEL_SALETXN).eq('tenant_id', tenantId).eq('ref_type', 'SALE'))),
          fetchWithCache('account_transactions', () => q(supabase.from('account_transactions').select(SEL_SALETXN).eq('tenant_id', tenantId).eq('ref_type', 'CLIENT_REFUND'))),
        ]);
        const k = keep(test);
        const failed = [sRes, eRes, pRes, cpRes, spRes, stRes, rfRes].find((r) => r?.error);
        if (failed) console.error('[daybook] a read of the day failed:', failed.error);
        return {
          error: failed ? failed.error : null,
          sales: k(sRes.data), expenses: k(eRes.data), purchases: k(pRes.data),
          clientPayments: k(cpRes.data), supplierPayments: k(spRes.data),
          saleReceipts: keepTxn(test)(stRes.data).filter(r => r.tenant_id === tenantId && r.ref_type === 'SALE'),
          clientRefunds: keepTxn(test)(rfRes.data).filter(r => r.tenant_id === tenantId && r.ref_type === 'CLIENT_REFUND'),
        };
      };

      const books = await fetchDayBookRecords();
      const drawer = (books || []).filter(d => (d.location_id || ALL_STORES) === (locationId || ALL_STORES));
      const anchor = carryAnchor(selectedDate, drawer);
      const from = anchor ? String(anchor.date).slice(0, 10) : null;

      const [day, between] = await Promise.all([
        readRows((b) => b.eq('date', selectedDate), (d) => d === selectedDate),
        from
          ? readRows((b) => b.gt('date', from).lt('date', selectedDate), (d) => d > from && d < selectedDate)
          : Promise.resolve({}),
      ]);
      setSales(day.sales);
      setExpenses(day.expenses);
      setPurchases(day.purchases);
      setClientPayments(day.clientPayments);
      setSupplierPayments(day.supplierPayments);
      setSaleReceipts(day.saleReceipts);
      setClientRefunds(day.clientRefunds);
      setGap(between);
      // Not awaited: the page does not wait for a label.
      // A failed one (null) leaves what is already known for the day.
      const asked = billIdsToCheck(day.saleReceipts, day.sales);
      if (asked.length) {
        readVoidedBillIds(supabase, tenantId, asked).then((ids) => {
          if (ids) setVoided((v) => ({ ...v, [`${tenantId}|${selectedDate}`]: ids }));
        });
      }
      const readErr = bookError.current || day.error || between.error || null;
      setError(readErr ? (readErr.message || String(readErr)) : null);
    } catch (err) {
      console.error('useDayBookData error:', err);
      setError(err?.message || 'The server did not answer.');
    } finally {
      setLoading(false);
      firstLoad.current = false;
    }
  }, [tenantId, selectedDate, locationId, fetchDayBookRecords]);

  fetchRef.current = fetchDay;
  useEffect(() => { fetchRef.current?.(); }, [tenantId, selectedDate, locationId]);
  useRefetchOnFocus(fetchDay);
  // Refresh now in the web top bar, and its "Last updated" (lib/refreshNow).
  usePageRead(fetchDay, { loading, error, enabled: !!tenantId });

  const getDayBookForDate = (date, locationId = ALL_STORES) =>
    dayBook.find(d => d.date === date && (d.location_id || ALL_STORES) === (locationId || ALL_STORES));

  const getPrevDayBook = (date, locationId = ALL_STORES) => {
    const loc = locationId || ALL_STORES;
    return [...dayBook]
      .filter(d => (d.location_id || ALL_STORES) === loc)
      .sort((a, b) => b.date.localeCompare(a.date))
      .find(d => d.date < date) || null;
  };

  const updateDayBook = async (record) => {
    const loc = record.location_id || ALL_STORES;
    const existing = dayBook.find(d => d.date === record.date && (d.location_id || ALL_STORES) === loc);
    const payload = {
      id: existing?.id || `DB-${record.date}-${loc.slice(0, 8)}-${tenantId}`.slice(0, 60),
      ...record,
      location_id: loc,
      tenant_id: tenantId,
    };
    const { error } = withStatus(await supabase
      .from('day_book').upsert(payload, { onConflict: 'tenant_id,date,location_id' }));
    if (!error) await fetchDayBookRecords();
    return { error };
  };

  return {
    sales, expenses, purchases, clientPayments, supplierPayments, saleReceipts, clientRefunds, dayBook, gap,
    voidedBillIds: voided[`${tenantId}|${selectedDate}`],
    loading,
    error,
    refetch: fetchDay,
    updateDayBook, getDayBookForDate, getPrevDayBook,
  };
}
