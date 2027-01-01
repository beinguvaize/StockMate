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
import { carryAnchor, otherCashRows, OTHER_CASH_KINDS } from '../lib/dayBook';
import { withStatus } from '../lib/serverReach';
import { generateUUID } from '../lib/utils';
import { shiftDay } from '../lib/dayBookView';
import { billIdsToCheck, readVoidedBillIds } from '../lib/voidedBills';

const ALL_STORES = '00000000-0000-0000-0000-000000000000';

// Narrow column lists — only what DayBook's ledger reads.
// updated_at is needed to tell money taken at the counter from money a later
// settlement wrote back onto the sale. Without it the DayBook credits a
// settlement to the day of the sale rather than the day it was received.
const SEL_SALES    = 'id, tenant_id, deleted_at, date, totalAmount, paidAmount, paymentStatus, status, voided_at, paymentMethod, location_id, created_at, updated_at, customerInfo, items';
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
// both would count them twice. Two more reads take the same columns: money paid
// back (CLIENT_REFUND) and money paid for purchases at the counter (PURCHASE).
// A fourth reads what else moved an account (OTHER_CASH_KINDS); the account ids
// say which of it was the drawer's.
// ref_type is selected because it is FILTERED on: fetchWithCache replays the
// query's filters against cached rows, so a column it filters by but does not
// select silently matches nothing offline (selectFilterAgreement.test.js).
const SEL_SALETXN = 'id, tenant_id, date, direction, amount, mode, ref_type, ref_id, note, location_id, account_id, counter_account_id, created_at';

// What is shown until the day on screen has been read.
const UNREAD = {
  key: null, complete: false, sales: [], expenses: [], purchases: [], clientPayments: [],
  supplierPayments: [], saleReceipts: [], clientRefunds: [], purchaseMoney: [], otherCash: [], gap: {}, seen: null, late: null, no: 0,
};

// The server's short text for a day's entries as they are now (20270269), or
// null when it did not answer. Asked before the rows are read and sent with a
// close, which is refused when they changed since.
async function readStamp(tenantId, date, locationId) {
  try {
    const { data, error } = await supabase.rpc('day_book_stamp', {
      p_tenant_id: tenantId, p_date: date, p_location_id: locationId || ALL_STORES,
    });
    if (error) throw error;
    return data;
  } catch (error) {
    console.error('[daybook] could not ask what the day holds:', error);
    return null;
  }
}

// Drawer cash that reached the cash book for days closed before this one, or,
// for a closed day, what it was closed with (20270316): `cash`, null when there is
// none to tell. `kept`: the server keeps such cash for the next open day; false on
// an older one, null when it did not answer: the day is then not fully read, and its
// stamp is not kept (readDay). The stamp has the cash too, so a close is refused
// when it changed since.
// No answer in LATE_WAIT_MS is none: the day is then shown and says so, where the
// request's own 30 seconds would be a page with nothing on it.
const LATE_WAIT_MS = 15000;
async function readLate(tenantId, date, locationId) {
  let timer;
  try {
    const { data, error } = await Promise.race([
      supabase.rpc('day_book_late_cash', {
        p_tenant_id: tenantId, p_date: date, p_location_id: locationId || ALL_STORES,
      }),
      new Promise((_, reject) => { timer = setTimeout(() => reject(new Error('no answer in time')), LATE_WAIT_MS); }),
    ]);
    if (error) throw error;
    return { cash: data == null ? null : Number(data), kept: true };
  } catch (error) {
    if (error?.code === 'PGRST202') return { cash: null, kept: false };
    console.error('[daybook] could not ask what arrived after the close:', error);
    return { cash: null, kept: null };
  } finally {
    clearTimeout(timer);
  }
}

export function useDayBookData(tenantId, selectedDate, locationId = ALL_STORES) {
  // The rows of one day, kept with the day they were read for and handed out
  // only while that is the day on screen. Otherwise a slow answer, or the rows
  // of the day just left, showed one day's money under another date.
  //   saleReceipts: ledger rows for sales, by day received.
  //   clientRefunds: money paid back to customers (cash return and refund),
  //   the cash-book rows the refund trigger posts, ref_type CLIENT_REFUND.
  //   purchaseMoney: what was paid for purchases at the counter, ref_type PURCHASE.
  //   otherCash: what else moved the drawer (otherCashRows).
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
  const book = useRef([]); // the day_book rows last read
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
    if (mine === bookReads.current && tenantId === shop.current) { book.current = all; setDayBook(all); }
    return all;
  }, [tenantId]);

  // Resolves once the rows are on screen; `late` is set while a slow read is still out.
  const readDay = useCallback(async () => {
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
        const read = (i, table, query, on = q) => fetchWithCache(table, () => {
          // A page at a time: the server answers 1,000 rows a request, and the
          // days since the drawer was last counted can hold more.
          sent[i] = fetchAllPages(() => inPageOrder(on(query()), table), { label: table })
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
          read(7, 'account_transactions', () => supabase.from('account_transactions').select(SEL_SALETXN).eq('tenant_id', tenantId).eq('ref_type', 'PURCHASE')),
          read(8, 'account_transactions', () => supabase.from('account_transactions').select(SEL_SALETXN).eq('tenant_id', tenantId).in('ref_type', OTHER_CASH_KINDS)),
          // Every column, as useAccounts reads it: both fill the same saved copy.
          read(9, 'accounts', () => supabase.from('accounts').select('*').is('deleted_at', null).eq('tenant_id', tenantId), (b) => b),
        ]);
        const k = keep(test);
        const rowsOf = ([sRes, eRes, pRes, cpRes, spRes, stRes, rfRes, pmRes, ocRes, acRes]) => ({
          sales: k(sRes.data), expenses: k(eRes.data), purchases: k(pRes.data),
          clientPayments: k(cpRes.data), supplierPayments: k(spRes.data),
          saleReceipts: keepTxn(test)(stRes.data).filter(r => r.tenant_id === tenantId && r.ref_type === 'SALE'),
          clientRefunds: keepTxn(test)(rfRes.data).filter(r => r.tenant_id === tenantId && r.ref_type === 'CLIENT_REFUND'),
          purchaseMoney: keepTxn(test)(pmRes.data).filter(r => r.tenant_id === tenantId && r.ref_type === 'PURCHASE'),
          otherCash: otherCashRows(keepTxn(test)(ocRes.data).filter(r => r.tenant_id === tenantId),
            (acRes.data || []).filter(a => a && a.tenant_id === tenantId)),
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

      const seen = await readStamp(tenantId, selectedDate, locationId);
      if (!current()) return;
      const books = await fetchDayBookRecords();
      // Stepped on meanwhile: the newest date reads, this one need not.
      if (!current()) return;
      const drawer = (books || []).filter(d => (d.location_id || ALL_STORES) === (locationId || ALL_STORES));
      const anchor = carryAnchor(selectedDate, drawer);
      const from = anchor ? String(anchor.date).slice(0, 10) : null;

      const [asked, day, between] = await Promise.all([
        readLate(tenantId, selectedDate, locationId),
        readRows((b) => b.eq('date', selectedDate), (d) => d === selectedDate),
        // Closed the day before: no days between, nothing to read.
        from && shiftDay(from, 1) < selectedDate
          ? readRows((b) => b.gt('date', from).lt('date', selectedDate), (d) => d > from && d < selectedDate)
          : Promise.resolve({}),
      ]);
      if (!current()) return;
      // A closed day's own row has what the server would answer.
      const closed = asked.kept === null && !bookError.current && drawer.find(d => d.date === selectedDate && d.is_closed);
      const late = closed ? { cash: closed.late_cash == null ? null : Number(closed.late_cash), kept: null, unread: false } : { ...asked, unread: asked.kept === null };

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
          purchaseMoney: day.purchaseMoney, otherCash: day.otherCash,
          // Late cash not answered: the closing may lack it, and the stamp, which has it, would let it pass.
          gap: between, seen: late.kept === null ? null : seen, late, no: mine,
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
        const late = Promise.all([day.late || day, between.late || between]).then(([lateDay, lateBetween]) => {
          if (!lateDay || !lateBetween || !current()) return;
          show({ ...lateDay, error: null }, { ...lateBetween, error: null }, bookError.current);
        });
        return { late }; // wrapped, so this read does not wait for it
      }
    } catch (err) {
      console.error('useDayBookData error:', err);
      if (current()) setFailed({ key, message: err?.message || 'The server did not answer.', book: !!bookError.current });
    }
  }, [tenantId, selectedDate, locationId, fetchDayBookRecords, key]);

  const newestRead = useRef(null);
  // Per day, this page's own opening and count saves: how many are unanswered,
  // and the number of the last read started before one was confirmed. Only a
  // later read has seen it.
  const ownSaves = useRef({});
  const fetchDay = useCallback(() => (newestRead.current = readDay()), [readDay]);
  // Until the newest read has landed: a focus or refresh read started meanwhile
  // takes over from an earlier one, which then ends without showing anything.
  const readLanded = async () => {
    let read;
    do {
      read = newestRead.current;
      await (await read)?.late;
    } while (read !== newestRead.current);
  };

  const mineNow = read.key === key ? read : UNREAD;
  const own = ownSaves.current[key];
  // The rows on screen were read after every save of this page's own.
  const readSinceSave = !own?.pending && mineNow.no > (own?.after || 0);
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

  // One id per thing pressed: pressed again unchanged while the first try is
  // unconfirmed, it is the same request, and the server writes it once.
  const lastTry = useRef(null);

  /**
   * Save the opening, the cash count or the close through save_day_book: the
   * server refuses a closed day, and posts a close's cash difference in the
   * same transaction (20270269).
   *   action  'OPENING' | 'COUNT' | 'CLOSE'
   * A close with physical null uses the count saved on the day, unless
   * countCleared says the person took it out. It is refused when the opening,
   * the count or an entry changed since this page read the day; the day is then
   * read again here, so the next press goes through. An opening, and a count that
   * makes the day's row, say what the page read as well (20270316): the server then
   * knows which late cash they were made without. Left out when it is not known, or
   * older than a save of this page's own: saved as before.
   */
  const saveDayBook = async (action, { date, locationId: loc = ALL_STORES, opening, closing, physical, totalSales, totalExpenses, note, countCleared }) => {
    if (action === 'CLOSE' && (!mineNow.seen || !readSinceSave)) {
      await fetchDay();
      return { error: { code: 'UNREAD', status: 400, message: 'This day could not be checked, so it was not closed. Close it again.' } };
    }
    // Its difference is against the closing on the page, which an opening saved
    // here and not read again has changed. An opening has no such
    // figure: the server works out itself what it was made without.
    if (action === 'COUNT' && (!mineNow.seen || !readSinceSave)) {
      await fetchDay();
      return { error: { code: 'UNREAD', status: 400, message: 'This day could not be checked, so the count was not saved. Save it again.' } };
    }
    const params = {
      p_tenant_id: tenantId, p_action: action, p_date: date, p_location_id: loc || ALL_STORES,
      p_opening: opening ?? null, p_closing: closing ?? null, p_physical: physical ?? null,
      p_total_sales: totalSales ?? null, p_total_expenses: totalExpenses ?? null, p_note: note || null,
      ...(action === 'CLOSE' ? { p_seen: mineNow.seen, p_count_cleared: !!countCleared }
        : mineNow.seen && readSinceSave && (action === 'OPENING' || !getDayBookForDate(date, loc)) && { p_seen: mineNow.seen }),
    };
    const key = JSON.stringify(params);
    if (lastTry.current?.key !== key) lastTry.current = { key, id: generateUUID() };
    let mark = null;
    if (action !== 'CLOSE') {
      const day = `${tenantId}|${date}|${loc || ALL_STORES}`;
      mark = ownSaves.current[day] ||= { pending: 0, after: 0 };
      mark.pending += 1;
    }
    let answer;
    try {
      answer = withStatus(await supabase.rpc('save_day_book', { ...params, p_op_id: lastTry.current.id }));
    } finally {
      if (mark) mark.pending -= 1;
    }
    const { data, error } = answer;
    if (mark && !error) mark.after = dayReads.current;
    if (!error) lastTry.current = null;
    // Refused because another device closed or changed the day: the page must show that.
    if (!error || ['DAY_CLOSED', 'OPENING_CHANGED', 'DAY_CHANGED'].includes(error.hint)) {
      await fetchDay();
      // The next close sends what this read saw, so a save is not done before it.
      if (action !== 'CLOSE') await readLanded();
    }
    // Refused: the row that stands, so the page can say which count is on it.
    const stands = error
      ? book.current.find(d => d.date === date && (d.location_id || ALL_STORES) === (loc || ALL_STORES)) : null;
    const closed = error?.hint === 'DAY_CLOSED' && stands?.is_closed ? stands : null;
    return { error, stands, closed, differencePosted: Number(data?.difference_posted) || 0 };
  };

  return {
    sales: mineNow.sales, expenses: mineNow.expenses, purchases: mineNow.purchases,
    clientPayments: mineNow.clientPayments, supplierPayments: mineNow.supplierPayments,
    saleReceipts: mineNow.saleReceipts, clientRefunds: mineNow.clientRefunds,
    purchaseMoney: mineNow.purchaseMoney, otherCash: mineNow.otherCash,
    dayBook, gap: mineNow.gap, late: mineNow.late?.cash ?? null, lateKept: mineNow.late?.kept ?? null, lateUnread: !!mineNow.late?.unread,
    voidedBillIds: voided[`${tenantId}|${selectedDate}`],
    loading,
    error,
    unread,
    readSinceSave,
    refetch: fetchDay,
    saveDayBook, getDayBookForDate,
  };
}
