// Day Book data — date-scoped + narrow columns.
//
// The Day Book shows ONE day. The shared useFinance/useSales hooks fetch the
// last 500 rows of every table (+ big jsonb) and are consumed by many pages, so
// we don't touch them. This hook fetches only the selected day's rows with only
// the columns the ledger needs — server-side filtered (`.eq('date', …)`) so the
// payload is a single day, not 500 rows. The day_book table itself is small and
// fetched in full (needed for opening-balance lookups + previous-day closing).
import { fetchAllPages } from '../lib/fetchAllPages';
import { inPageOrder } from '../lib/pageOrder';
import { useState, useEffect, useCallback, useRef } from 'react';
import { fetchWithCache } from '../lib/offline/hookAdapter';
import { supabase } from '../lib/supabase';
import useRefetchOnFocus from './useRefetchOnFocus';
import { usePageRead } from './usePageRead';
import { addUp, carryAnchor } from '../lib/dayBook';
import { sameClose } from '../lib/dayCloseSent';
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

// What is shown until the day on screen has been read.
const UNREAD = {
  key: null, complete: false, sales: [], expenses: [], purchases: [], clientPayments: [],
  supplierPayments: [], saleReceipts: [], clientRefunds: [], gap: {},
};

export function useDayBookData(tenantId, selectedDate, locationId = ALL_STORES) {
  // The rows of one day, kept with the day they were read for and handed out
  // only while that is the day on screen. Otherwise a slow answer, or the rows
  // of the day just left, showed one day's money under another date.
  //   saleReceipts: ledger rows for sales, by day received.
  //   clientRefunds: money paid back to customers (cash return and refund),
  //   the cash-book rows the refund trigger posts, ref_type CLIENT_REFUND.
  //   gap: money rows of the days between the drawer's last count and this
  //   day, so a carried opening adds every one of them.
  const [read, setRead]                       = useState(UNREAD);
  const [dayBook, setDayBook]                 = useState([]); // day_book records (for lookups)
  // Voided bills of OTHER days that today's cash rows belong to: a label only.
  // Kept per shop and day, so an answer only ever lands on the day it was asked
  // for: a late one cannot wipe the labels of the day now on screen.
  const [voided, setVoided]                   = useState({});
  // The server's reason when a read of the day failed. It used to be dropped
  // (a failed read showed as a day with no transactions); now Refresh now in
  // the top bar can say it.
  const [failed, setFailed]                   = useState({ key: null, message: null, book: false });
  const bookError = useRef(null);
  const fetchRef = useRef(null);

  const key = `${tenantId}|${selectedDate}|${locationId}`;
  const onScreen = useRef(key);
  onScreen.current = key;
  const shop = useRef(tenantId);
  shop.current = tenantId;
  // The newest read of each kind: an older one answering late is dropped.
  const dayReads = useRef(0);
  const bookReads = useRef(0);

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
    const mine = ++bookReads.current;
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
    if (mine === bookReads.current && tenantId === shop.current) setDayBook(all);
    return all;
  }, [tenantId]);

  const fetchDay = useCallback(async () => {
    // A refresh still held for a day already left reads nothing.
    if (!tenantId || !selectedDate || key !== onScreen.current) return;
    const mine = ++dayReads.current;
    const current = () => mine === dayReads.current && key === onScreen.current;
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
      // With the saved copy on (every web shop), fetchWithCache does not throw:
      // on an error, or after 3 seconds, it answers with the browser's copy AND
      // an error. So each query is also kept here: the server's own answer,
      // however late, is what corrects the screen (`late`).
      const readRows = async (q, test) => {
        const sent = [];
        const read = (i, table, query) => fetchWithCache(table, () => {
          // A page at a time: the server answers 1,000 rows a request, and the
          // days since the drawer was last counted can hold more.
          sent[i] = fetchAllPages(() => inPageOrder(q(query()), table), { label: table })
            .then((res) => (res.complete || res.error ? res : { ...res, error: new Error(`${table}: too many rows to read`) }));
          sent[i].catch(() => {}); // awaited below only when the read fails
          return sent[i];
        });
        const answers = await Promise.all([
          read(0, 'sales', () => supabase.from('sales').select(SEL_SALES).is('deleted_at', null).eq('tenant_id', tenantId)),
          read(1, 'expenses', () => supabase.from('expenses').select(SEL_EXPENSE).is('deleted_at', null).eq('tenant_id', tenantId)),
          read(2, 'purchases', () => supabase.from('purchases').select(SEL_PURCHASE).is('deleted_at', null).eq('tenant_id', tenantId)),
          read(3, 'client_payments', () => supabase.from('client_payments').select(SEL_CLIENTPAY).is('deleted_at', null).eq('tenant_id', tenantId)),
          read(4, 'supplier_payments', () => supabase.from('supplier_payments').select(SEL_SUPPLIERPAY).eq('tenant_id', tenantId).is('deleted_at', null)),
          read(5, 'account_transactions', () => supabase.from('account_transactions').select(SEL_SALETXN).eq('tenant_id', tenantId).eq('ref_type', 'SALE')),
          read(6, 'account_transactions', () => supabase.from('account_transactions').select(SEL_SALETXN).eq('tenant_id', tenantId).eq('ref_type', 'CLIENT_REFUND')),
        ]);
        const k = keep(test);
        const rowsOf = ([sRes, eRes, pRes, cpRes, spRes, stRes, rfRes]) => ({
          sales: k(sRes.data), expenses: k(eRes.data), purchases: k(pRes.data),
          clientPayments: k(cpRes.data), supplierPayments: k(spRes.data),
          saleReceipts: keepTxn(test)(stRes.data).filter(r => r.tenant_id === tenantId && r.ref_type === 'SALE'),
          clientRefunds: keepTxn(test)(rfRes.data).filter(r => r.tenant_id === tenantId && r.ref_type === 'CLIENT_REFUND'),
        });
        const failed = answers.find((r) => r?.error);
        if (!failed) return { ...rowsOf(answers), error: null, late: null };
        console.error('[daybook] a read of the day failed:', failed.error);
        // The rows if every failed read is answered well after all, else null.
        const late = Promise.all(answers.map(async (r, i) => {
          if (!r.error) return r;
          const answer = sent[i] ? await sent[i] : null;
          return answer && !answer.error ? answer : null;
        })).then((all) => (all.every(Boolean) ? rowsOf(all) : null), () => null);
        return { ...rowsOf(answers), error: failed.error, late };
      };

      const books = await fetchDayBookRecords();
      // Stepped on meanwhile: the newest date reads, this one need not.
      if (!current()) return;
      const drawer = (books || []).filter(d => (d.location_id || ALL_STORES) === (locationId || ALL_STORES));
      const anchor = carryAnchor(selectedDate, drawer);
      const from = anchor ? String(anchor.date).slice(0, 10) : null;

      const [day, between] = await Promise.all([
        readRows((b) => b.eq('date', selectedDate), (d) => d === selectedDate),
        from
          ? readRows((b) => b.gt('date', from).lt('date', selectedDate), (d) => d > from && d < selectedDate)
          : Promise.resolve({}),
      ]);
      if (!current()) return;

      // Puts an answer for the day on screen there. `complete` is false when a
      // read failed and these rows are the saved copy's: a day first read so is
      // shown as not read, and a day already read keeps the figures it has.
      const show = (day, between, readError) => {
        const complete = !day.error && !between.error;
        setRead((prev) => (!complete && prev.key === key && prev.complete ? prev : {
          key, complete,
          sales: day.sales, expenses: day.expenses, purchases: day.purchases,
          clientPayments: day.clientPayments, supplierPayments: day.supplierPayments,
          saleReceipts: day.saleReceipts, clientRefunds: day.clientRefunds,
          gap: between,
        }));
        // Not awaited: the page does not wait for a label.
        // A failed one (null) leaves what is already known for the day.
        const asked = billIdsToCheck(day.saleReceipts, day.sales);
        if (asked.length) {
          readVoidedBillIds(supabase, tenantId, asked).then((ids) => {
            if (ids) setVoided((v) => ({ ...v, [`${tenantId}|${selectedDate}`]: ids }));
          });
        }
        setFailed({ key, message: readError ? (readError.message || String(readError)) : null, book: !!bookError.current });
      };
      show(day, between, bookError.current || day.error || between.error || null);

      if (day.error || between.error) {
        Promise.all([day.late || day, between.late || between]).then(([lateDay, lateBetween]) => {
          if (!lateDay || !lateBetween || !current()) return;
          show({ ...lateDay, error: null }, { ...lateBetween, error: null }, bookError.current);
        });
      }
    } catch (err) {
      console.error('useDayBookData error:', err);
      if (current()) setFailed({ key, message: err?.message || 'The server did not answer.', book: !!bookError.current });
    }
  }, [tenantId, selectedDate, locationId, fetchDayBookRecords, key]);

  const mineNow = read.key === key ? read : UNREAD;
  const error = failed.key === key ? failed.message : null;
  // Nothing trustworthy to show: this day's rows never arrived from the server,
  // or the day book (opening, count, closed) could not be read.
  const unread = (read.key === key && !read.complete) || (error !== null && (read.key !== key || failed.book));
  // Loading until this day has been read or has failed.
  const loading = !!(tenantId && selectedDate) && read.key !== key && failed.key !== key;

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

  // `opening` goes into a day that has no row yet: a day that has one keeps the
  // opening the server holds.
  const updateDayBook = async (record, { opening } = {}) => {
    const loc = record.location_id || ALL_STORES;
    // The row as the server has it now: this page's list can be old, and a day
    // closed since then (another device, another tab) is never written again.
    const notWritten = (message) => ({ error: Object.assign(new Error(message), { code: 'DAY_NOT_WRITTEN' }) });
    const now = await supabase.from('day_book').select('id, is_closed, closed_at, variance, opening_balance, physical_cash')
      .eq('tenant_id', tenantId).eq('date', record.date).eq('location_id', loc).is('deleted_at', null).limit(1);
    if (now.error) return notWritten('Could not check whether this day is already closed, so nothing was saved. Try again.');
    const existing = now.data?.[0];
    if (existing?.is_closed) {
      await fetchDayBookRecords();
      // The very close being sent: saved before, its answer lost.
      if (sameClose(existing.closed_at, record.closed_at)) return { error: null, closed: existing };
      return notWritten('This day is already closed. Nothing was changed.');
    }
    // A close worked from a row that has changed since is refused. The row's
    // opening as this page read it is compared, not the one on screen, which can
    // be carried from the day before; with no row read, the one on screen is.
    if (record.is_closed && existing) {
      const read = getDayBookForDate(record.date, loc);
      const had = read ? read.opening_balance : record.opening_balance;
      if (Math.abs(addUp(existing.opening_balance, -(Number(had) || 0))) >= 0.01) {
        await fetchDayBookRecords();
        return notWritten('The opening balance changed since this page read it, so the day was not closed. Check the figures and close again.');
      }
    }
    let answer;
    if (existing && opening !== undefined) {
      // A count: only the count. Its difference is from the opening held now,
      // which another tab may have changed since this page read it.
      const variance = addUp(record.variance, opening, -(Number(existing.opening_balance) || 0));
      answer = await supabase.from('day_book').update({ physical_cash: record.physical_cash, variance })
        .eq('tenant_id', tenantId).eq('id', existing.id).select('id');
      if (!answer.error && !answer.data?.length) return notWritten('The count was not saved. Try again.');
    } else {
      const payload = {
        id: existing?.id || `DB-${record.date}-${loc.slice(0, 8)}-${tenantId}`.slice(0, 60),
        ...(opening === undefined ? {} : { opening_balance: opening }),
        ...record,
        location_id: loc,
        tenant_id: tenantId,
      };
      answer = await supabase.from('day_book').upsert(payload, { onConflict: 'tenant_id,date,location_id' });
    }
    const { error } = withStatus(answer);
    if (!error) await fetchDayBookRecords();
    return { error };
  };

  return {
    sales: mineNow.sales, expenses: mineNow.expenses, purchases: mineNow.purchases,
    clientPayments: mineNow.clientPayments, supplierPayments: mineNow.supplierPayments,
    saleReceipts: mineNow.saleReceipts, clientRefunds: mineNow.clientRefunds,
    dayBook, gap: mineNow.gap,
    voidedBillIds: voided[`${tenantId}|${selectedDate}`],
    loading,
    error,
    unread,
    refetch: fetchDay,
    updateDayBook, getDayBookForDate, getPrevDayBook,
  };
}
