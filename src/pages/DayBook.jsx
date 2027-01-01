import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  Calendar, Save, ChevronLeft, ChevronRight, ChevronDown, Check,
  RefreshCcw, FileText, Lock, Banknote, Receipt, History,
} from 'lucide-react';
import { useAuth } from '../context/AuthContext';
import { useTenant } from '../context/TenantContext';
import { useDayBookData } from '../hooks/useDayBookData';
import { useNotifications } from '../context/NotificationContext';
import { useInventory } from '../hooks/useInventory';
import { useOffline } from '../context/OfflineContext';
import { SkeletonCards, SkeletonRows } from '../components/ui/States';
import { Button } from '../components/ui/button';
import { Badge } from '../components/ui/badge';
import { Eyebrow } from '../components/ui/FigureStrip';
import { RowMenu, MenuItem } from '../components/ui/RowMenu';
import { Table, TableHeader, TableBody, TableRow, TableHead, TableCell } from '../components/ui/table';
import WriteFailure from '../components/invoices/WriteFailure';
import { mayHaveCommitted } from '../lib/serverReach';
import DailyLedgerDetail from '../components/reports/DailyLedgerDetail';
import BankReconciliation from '../components/daybook/BankReconciliation';
import CloseDayDialog from '../components/daybook/CloseDayDialog';
import BillsNotSentDialog from '../components/daybook/BillsNotSentDialog';
import DayBookHistory from '../components/daybook/DayBookHistory';
import { Tile, Tiles, Box, Line, LateLine, OpenLine, VarianceStrip, Banner, AmountField, money } from '../components/daybook/parts';
import {
  ALL_STORES, buildDayLedger, carriedOpeningFor, carriedLabel, closedDayVerdict, varianceOf, varianceLook, dayPills, methodLabel, entryPill,
  dayLabel, timeLabel, closedAtLabel, shiftDay,
} from '../lib/dayBookView';
import { shadowDayBook } from '../lib/rustcore/dayBookShadow';
import { addUp, carryAnchor } from '../lib/dayBook';
import { billsNotSent } from '../lib/dayCloseQueue';
import { NO_DIFFERENCE, countWords, explainedBy, lateWords } from '../lib/lateCash';
import { queuedBetween, refusedBetweenWords } from '../lib/dayBetweenQueue';
import { todayISOInAppTZ, cn } from '../lib/utils';


/**
 * Day Book (web redesign, approved mockups daybook-01 to 12).
 *
 * The ledger is lib/dayBookView.buildDayLedger, moved out of this page
 * unchanged. The opening, the count and the close go through
 * useDayBookData.saveDayBook: the server refuses a closed day and posts the
 * cash difference with the close.
 */
const DayBook = () => {
  const { hasPermission, currentUser } = useAuth();
  const { currentTenantId, businessProfile } = useTenant();
  const currentUserId = currentUser?.id || null;
  const [selectedDate, setSelectedDate] = useState(todayISOInAppTZ());
  const [storeFilter,    setStoreFilter]   = useState(ALL_STORES);
  const {
    sales, expenses, clientPayments, purchases, purchaseMoney, supplierPayments, saleReceipts, clientRefunds, otherCash, dayBook, gap, late, lateKept, lateUnread: lateFailed, voidedBillIds,
    loading: dbLoading, unread, readSinceSave, saveDayBook, getDayBookForDate, refetch,
  } = useDayBookData(currentTenantId, selectedDate, storeFilter);
  const { addNotification } = useNotifications();
  const { inventoryLocations } = useInventory(currentTenantId);

  const posStores = (inventoryLocations || []).filter(l => (l.type || 'WAREHOUSE') !== 'VEHICLE' && !l.deleted_at);

  const cy = businessProfile?.currencySymbol || '₹';
  const today = todayISOInAppTZ();

  const [openingInput,   setOpeningInput]  = useState('');
  const [physicalCash,   setPhysicalCash]  = useState('');
  const [isSaving,       setIsSaving]      = useState(false);
  const [isClosing,      setIsClosing]     = useState(false);
  const [showReport,     setShowReport]    = useState(false);
  const [showHistory,    setShowHistory]   = useState(false);
  const [closeModal,     setCloseModal]    = useState(null); // { count } the saved count shown when it was opened
  const [failure,        setFailure]       = useState(null); // { error, noun }

  const record = getDayBookForDate(selectedDate, storeFilter);
  const { syncNow, pendingCount, failedCount } = useOffline();
  const between = useCallback(() => {
    const drawer = (dayBook || []).filter(r => (r.location_id || ALL_STORES) === storeFilter);
    return queuedBetween(currentTenantId, {
      after: carryAnchor(selectedDate, drawer)?.date?.slice(0, 10), before: selectedDate, store: storeFilter, sales: gap?.sales || [],
    });
  }, [currentTenantId, dayBook, selectedDate, storeFilter, gap]);

  // A carried opening is made of the server's rows. Entries of the days it goes
  // over that are still in this browser are sent first, once per day opened;
  // while one cannot go, nothing is offered, and the page says what waits.
  //   { of, what }  of: the day asked about; what: the words, null for none
  const [carryWaits, setCarryWaits] = useState({});
  const [askAgain, setAskAgain] = useState(0);
  const carryDay = `${currentTenantId}|${selectedDate}|${storeFilter}`;
  const carries = !dbLoading && !unread && !record?.id && !!carriedOpeningFor({ selectedDate, dayBook, storeFilter, ...gap });
  const looking = useRef({ day: null, sent: null, busy: false, missed: false, had: false, pending: 0 });
  looking.current.day = carryDay;
  const lookBetween = async (again) => {
    const now = looking.current;
    if (now.busy) { now.missed = true; return; }
    now.busy = true;
    const ask = async () => {
      try { return (await between()).waiting; } catch (err) {
        console.error('[daybook] the entries waiting in this browser could not be read:', err);
        return 'entries this browser could not read';
      }
    };
    try {
      let what = await ask();
      if (what && (again || now.sent !== carryDay)) {
        now.sent = carryDay;
        now.had = true;
        setCarryWaits({ of: carryDay, what, sending: true });
        await syncNow();
        what = await ask();
      }
      // Something went: the day is read again before its cash is offered.
      if (!what && (now.had || pendingCount < now.pending)) await refetch?.();
      Object.assign(now, { had: !!what, pending: pendingCount });
      if (now.day === carryDay) setCarryWaits({ of: carryDay, what });
    } finally {
      now.busy = false;
      // Another day was opened, or the queue or the rows changed, meanwhile.
      if (now.missed) { now.missed = false; setAskAgain(n => n + 1); }
    }
  };
  useEffect(() => { if (carries) lookBetween(); }, [carries, carryDay, between, pendingCount, failedCount, askAgain]); // eslint-disable-line react-hooks/exhaustive-deps
  const waitsBefore = carries && carryWaits.of === carryDay ? carryWaits : null;
  const noCarry = carries && !!waitsBefore?.what;

  const ledger = useMemo(() => buildDayLedger({
    sales, expenses, clientPayments, purchases, purchaseMoney, supplierPayments, saleReceipts, clientRefunds, otherCash, dayBook,
    selectedDate, storeFilter, record, gap, voidedBillIds, noCarry, late,
  }), [late, noCarry, sales, expenses, clientPayments, purchases, purchaseMoney, supplierPayments, saleReceipts, clientRefunds, otherCash, dayBook, selectedDate, storeFilter, record, gap, voidedBillIds]);

  // Cash that came after the last count, and what of that count it explains (lib/lateCash).
  // The server did not say: the closing may lack it, and the day is not closed on that.
  const lateUnread = !!lateFailed && !dbLoading && !unread;
  const lateBy = explainedBy(ledger.lateCash, carryAnchor(selectedDate, (dayBook || []).filter(r => (r.location_id || ALL_STORES) === storeFilter)), ledger.hasOpening ? ledger.openingBal : null);
  const lateSays = { money: (n) => money(n, cy), day: (d) => dayLabel(d, { year: false }) };
  const lateCountWords = (diff) => countWords(diff, ledger.lateCash, lateBy, lateSays);

  // The Rust core's second opinion (lib/rustcore/dayBookShadow): shows and changes nothing.
  const dayRead = !dbLoading && !unread && !noCarry;
  React.useEffect(() => {
    if (dayRead) shadowDayBook(currentTenantId, {
      sales, expenses, clientPayments, purchaseMoney, supplierPayments, saleReceipts, clientRefunds, otherCash, dayBook,
      selectedDate, storeFilter, record, gap,
    }, ledger);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [dayRead, ledger]);

  const isDeficit  = ledger.closingBal < 0;
  // Not against a closing that may lack the late cash.
  const variance   = lateUnread ? null : varianceOf(physicalCash, ledger.closingBal);
  const isFuture   = selectedDate > today;
  // Every Day Book write (opening, count, close, bank matches) needs the
  // Day Book edit permission; the server enforces the same rule.
  // A day that could not be read is read-only: closing it would save zeros.
  const canEdit    = hasPermission('daybook', 'edit') && !unread && !dbLoading;

  // The field shows the saved count, also one saved on another device, until
  // someone types in it. `shownCount` is the saved count it was last given.
  const savedCount = ledger.savedPhysicalCash != null ? String(ledger.savedPhysicalCash) : '';
  const shownCount = React.useRef('');
  const countDay = React.useRef(null);
  React.useEffect(() => {
    const day = `${selectedDate}|${storeFilter}`;
    const other = countDay.current !== day;
    if (other) setFailure(null);
    countDay.current = day;
    if (!other && physicalCash !== shownCount.current && parseFloat(physicalCash) !== parseFloat(savedCount)) return;
    shownCount.current = savedCount;
    setPhysicalCash(savedCount);
  }, [selectedDate, storeFilter, savedCount]); // eslint-disable-line react-hooks/exhaustive-deps

  // Days with an opening or count save still out. Closing one waits: until the
  // day is read again the page holds what it saw before its own save, and the
  // server would refuse the close as changed.
  const [savingDays, setSavingDays] = useState([]);
  const dayOnScreen = `${selectedDate}|${storeFilter}`;
  // A later read of this day than the save's own frees it too.
  const closeHeld = savingDays.includes(dayOnScreen) && !readSinceSave;
  // A hold that lasts is explained under the button.
  const [longHold, setLongHold] = useState(false);
  React.useEffect(() => {
    if (!closeHeld) return undefined;
    const timer = setTimeout(() => setLongHold(true), 3000);
    return () => { clearTimeout(timer); setLongHold(false); };
  }, [closeHeld, dayOnScreen]);
  const save = async (action, record) => {
    const day = dayOnScreen;
    setSavingDays(days => [...days, day]);
    try {
      return await saveDayBook(action, record);
    } finally {
      setSavingDays(days => days.filter((_, i) => i !== days.indexOf(day)));
    }
  };

  const fail = (noun, error) => { console.error(`[daybook] ${noun} failed`, error); setFailure({ noun, error }); };

  // ── Actions (the same writes as before the redesign) ──────────────────────
  const failOpening = (error) => {
    fail('opening balance', error);
    addNotification?.(mayHaveCommitted(error)
      ? `Couldn't confirm the opening balance: ${error.message || 'no answer'}. It may have been saved; check again before changing it.`
      : `Could not save opening balance: ${error.message || 'error'}`, 'error');
  };
  const handleSaveOpening = async () => {
    if (!canEdit || isSaving || !openingInput) return;
    setIsSaving(true);
    setFailure(null);
    const { error } = await save('OPENING', { date: selectedDate, locationId: storeFilter, opening: parseFloat(openingInput) });
    setIsSaving(false);
    if (error) { failOpening(error); return; } // keep the input so the user can retry
    addNotification?.('Opening balance saved', 'success');
    setOpeningInput('');
  };

  const handleUseCarried = async () => {
    if (!canEdit || !ledger.carried) return;
    setIsSaving(true);
    setFailure(null);
    const { error } = await save('OPENING', { date: selectedDate, locationId: storeFilter, opening: ledger.carried.opening });
    if (error) failOpening(error);
    setIsSaving(false);
  };

  const handleSavePhysicalCash = async () => {
    const pc = parseFloat(physicalCash);
    if (!canEdit || isNaN(pc) || closeHeld) return;
    setFailure(null);
    const res = await save('COUNT', { date: selectedDate, locationId: storeFilter, opening: ledger.openingBal, closing: ledger.closingBal, physical: pc });
    if (res?.error) fail('cash count', res.error);
  };

  // `physicalCount` null: no count in the dialog. `cleared`: there was one, and it was taken out.
  const handleCloseDay = async (physicalCount, note, cleared) => {
    if (!canEdit || isClosing || closeHeld) return;
    const typed = physicalCash !== '' && parseFloat(physicalCash) !== parseFloat(shownCount.current);
    setIsClosing(true);
    setFailure(null);
    const res = await saveDayBook('CLOSE', {
      date:          selectedDate,
      locationId:    storeFilter,
      opening:       ledger.openingBal,
      closing:       ledger.closingBal,
      physical:      physicalCount,
      countCleared:  cleared,
      totalSales:    addUp(ledger.cashSales, ledger.bankSales, ledger.creditSales),
      totalExpenses: addUp(ledger.totalExpenses, ledger.totalPurchPaid),
      note,
    });
    let { error } = res;
    if (res.closed && physicalCount !== null && Number(res.closed.physical_cash ?? NaN) !== physicalCount) {
      const kept = res.closed.physical_cash == null ? 'without a count' : `with a count of ${money(Number(res.closed.physical_cash), cy)}`;
      error = { ...error, message: `This day is already closed, ${kept}. The count you entered, ${money(physicalCount, cy)}, was not used.` };
    }
    // Another device saved a count while this page holds an unsaved one: name theirs.
    const theirs = res.stands?.physical_cash == null ? null : Number(res.stands.physical_cash);
    if (error?.hint === 'DAY_CHANGED' && typed && theirs !== null && theirs !== ledger.savedPhysicalCash) {
      error = { ...error, message: `Another device saved a count of ${money(theirs, cy)}, so the day was not closed. Check the figures and press Close again.` };
    }
    if (error) {
      fail('day close', error);
      addNotification?.(mayHaveCommitted(error)
        ? `Couldn't confirm the close: ${error.message || 'no answer'}. Close it again to check: it is closed only once.`
        : `Close failed: ${error.message || 'error'}`, 'error');
    } else {
      addNotification?.('Day closed & locked', 'success');
    }
    setIsClosing(false);
  };

  // ── Bills of this day still in this browser ───────────────────────────────
  // Looked for when Close is pressed, and again when it is confirmed. The
  // question stays until they are sent, or the person closes without them.
  // { day, found, held, sending, tried }; held: what the close dialog gave back.
  const [notSent, setNotSent] = useState(null);
  const asking = React.useRef(null);        // one answer per question
  const agreed = React.useRef(new Set());   // the bills this close may go without
  const ask = (q) => { asking.current = q && {}; setNotSent(q); };
  // `before`: the words on entries refused on the days before that nobody closed.
  const lookForBills = async () => {
    try {
      const found = await billsNotSent(currentTenantId, { date: selectedDate, store: storeFilter, onServer: sales || [], payments: clientPayments || [], receipts: saleReceipts || [] });
      const { refused } = await between();
      const carried = carriedOpeningFor({ selectedDate, dayBook, storeFilter, ...gap });
      const before = refusedBetweenWords(refused, { opening: ledger.openingBal, carried: carried ? carried.opening : null, kept: lateKept, money: v => money(v, cy) });
      return { ...found, before };
    } catch (err) {
      console.error('[daybook] the bills waiting in this browser could not be read:', err);
      return null;
    }
  };
  // `cash`: what is not to be counted, said where the cash is counted.
  const openClose = (held, found) => { ask(null); setCloseModal({ day: dayOnScreen, count: shownCount.current, ...held, cash: found?.cash, before: found?.before }); };
  const sameCash = (found, held) => JSON.stringify([found?.cash || null, found?.before || null]) === JSON.stringify([held.cash || null, held.before || null]);
  const startClose = async () => {
    // Nothing to count against yet: the day is read again instead.
    if (lateUnread) {
      addNotification?.('This day could not be checked, so it was not closed. Close it again.', 'warning');
      await refetch?.();
      return;
    }
    agreed.current = new Set();
    const found = await lookForBills();
    if (found && !found.ids.length) openClose(null, found);
    else ask({ day: dayOnScreen, found });
  };
  const confirmClose = async (held) => {
    setCloseModal(null);
    const found = await lookForBills();
    if (found ? found.ids.every(id => agreed.current.has(id)) : agreed.current.has('unread')) {
      if (!found || sameCash(found, held)) { closeHeldDay(held); return; }
      // A bill went meanwhile: the cash that was not to be counted is another.
      openClose(held, found);
      addNotification?.('Something that waited has changed or gone, so the day was not closed. Check the cash count.', 'warning');
      refetch?.();
    } else ask({ day: dayOnScreen, found, held });
  };
  const closeHeldDay = ({ pc, note, count }) => handleCloseDay(pc, note, pc === null && count !== '');
  const closeWithout = () => {
    const { found, held } = notSent;
    agreed.current = new Set(found ? found.ids : ['unread']);
    ask(null);
    // The count typed was made before this cash was named: back to it.
    if (held && (!found || sameCash(found, held))) closeHeldDay(held);
    else openClose(held, found);
  };
  // A bill named before is gone or changed: it can be in the server's figures
  // now, so the day is read again. None left: on to the close, from those.
  const lookAgain = async () => {
    const mine = asking.current;
    const before = notSent.found?.bills;
    const found = await lookForBills();
    const gone = found && !found.ids.length;
    const now = new Set(found?.bills.map(b => JSON.stringify(b)));
    if (!before || before.some(b => !now.has(JSON.stringify(b)))) await refetch?.();
    if (!mine || asking.current !== mine) return;
    if (gone) openClose(notSent.held, found);
    else setNotSent(q => ({ ...q, found }));
  };
  const sendNow = async () => {
    const mine = asking.current;
    if (notSent.found) {
      setNotSent(q => ({ ...q, sending: true }));
      await syncNow();
    }
    await lookAgain();
    if (asking.current === mine) setNotSent(q => q && { ...q, sending: false, tried: !!notSent.found });
  };
  // Sent or refused meanwhile by itself.
  React.useEffect(() => { if (notSent) lookAgain(); }, [pendingCount, failedCount]); // eslint-disable-line react-hooks/exhaustive-deps

  if (showHistory) {
    return (
      <DayBookHistory bookNow={unread || lateUnread || dbLoading ? undefined : { date: selectedDate, location: storeFilter, closing: ledger.closingBal }} dayBook={dayBook || []} cy={cy} today={today} selectedDate={selectedDate}
        onBack={() => setShowHistory(false)}
        onPick={(d) => { setSelectedDate(d); setShowHistory(false); }} />
    );
  }

  const storeName = storeFilter === ALL_STORES ? 'All Stores' : posStores.find(s => s.id === storeFilter)?.name || 'All Stores';
  const net = addUp(ledger.cashIn, -ledger.cashOut);
  const noRows = ledger.entries.length === 0;
  const countLook = varianceLook(variance);
  const closedVerdict = ledger.isLocked ? closedDayVerdict({
    savedCounted: ledger.savedPhysicalCash, savedVariance: ledger.savedVariance,
    savedClosing: record?.closing_balance, bookNow: ledger.closingBal,
  }) : null;
  const savedLook = lateUnread ? null : varianceLook(closedVerdict ? closedVerdict.variance : ledger.savedVariance);
  const varWords = (look, v) => look && (look.exact ? 'Exact match' : money(v, cy, { signed: true, plus: true }));

  return (
    <div className="flex flex-col pb-16">

      {/* ── Page head ─────────────────────────────────────────────────────── */}
      <div className="m-rise mb-4 flex flex-wrap items-start gap-3">
        <div className="flex min-w-0 flex-1 items-center gap-3">
          <div className="min-w-0">
            <h2 className="font-tight text-[22px] font-semibold leading-[1.15] tracking-[-0.02em]">Day Book</h2>
            <p className="mt-[3px] text-[13px] text-body">Cash &amp; transaction ledger</p>
          </div>
          {/* Per-store cash drawer when the shop has more than one store. */}
          {posStores.length > 1 && (
            <RowMenu label="Store" width={240}
              trigger={({ ref, onClick, open }) => (
                <button ref={ref} type="button" onClick={onClick} aria-haspopup="menu" aria-expanded={open}
                  className="m-press inline-flex items-center gap-1.5 rounded-pill py-[7px] pl-3.5 pr-3 font-tight text-[13px] font-semibold text-ink-2 shadow-[inset_0_0_0_1px_var(--color-line)] hover:bg-tile">
                  {storeName}<ChevronDown size={14} className="text-mute" />
                </button>
              )}>
              {(close) => [{ id: ALL_STORES, name: 'All Stores' }, ...posStores].map(s => (
                <MenuItem key={s.id} icon={storeFilter === s.id ? Check : undefined} onClick={() => { close(); setStoreFilter(s.id); }}>
                  {storeFilter !== s.id && <span className="inline-block w-4" />}{s.name}
                </MenuItem>
              ))}
            </RowMenu>
          )}
        </div>

        <div className="flex flex-wrap items-center gap-2 no-print">
          <Button variant="outline" size="icon" className="h-[34px] w-[34px]" aria-label="Previous day" onClick={() => setSelectedDate(d => shiftDay(d, -1))}><ChevronLeft /></Button>
          <label className="inline-flex h-[34px] items-center gap-2 rounded-[10px] bg-surface px-3 text-[13px] text-ink shadow-[inset_0_0_0_1px_var(--color-line)] focus-within:shadow-[inset_0_0_0_2px_var(--color-ink)]">
            <Calendar size={14} className="text-mute" aria-hidden="true" />
            <input type="date" aria-label="Day" value={selectedDate} onChange={e => setSelectedDate(e.target.value)}
              className="bg-transparent tabular-nums outline-none" />
          </label>
          <Button variant="outline" size="icon" className="h-[34px] w-[34px]" aria-label="Next day" disabled={selectedDate >= today}
            onClick={() => setSelectedDate(d => shiftDay(d, 1))}><ChevronRight /></Button>
          {selectedDate !== today && <Button variant="outline" size="sm" onClick={() => setSelectedDate(today)}>Today</Button>}
          <Button variant="outline" size="sm" onClick={() => setShowHistory(true)}><History /> History</Button>
          <Button variant="dark" size="sm" disabled={unread || lateUnread || dbLoading} onClick={() => setShowReport(true)}><FileText /> Report</Button>
        </div>
      </div>

      {/* ── Date + status ─────────────────────────────────────────────────── */}
      <div className="m-rise -mt-1 mb-3.5 flex flex-wrap items-center gap-2.5" style={{ '--i': 1 }}>
        <b className="font-tight text-[15px] font-semibold">{dayLabel(selectedDate)}</b>
        {/* A day that was not read is not said to be unopened. */}
        {!dbLoading && dayPills({ isLocked: ledger.isLocked, hasOpening: ledger.hasOpening || unread, isFuture }).map(p => (
          <Badge key={p.label} tone={p.tone}>{p.label}</Badge>
        ))}
      </div>

      {dbLoading ? (
        <div role="status" aria-label="Reading the day">
          <SkeletonCards count={4} className="mb-5" />
          <SkeletonRows rows={9} />
        </div>
      ) : (<>
        {unread && (
          <div role="alert">
            <Banner tone="amber" className="mb-3.5">
              <b className="font-semibold">Could not read this day.</b> The figures below may not be complete, so it cannot be closed or changed.{' '}
              <button type="button" className="font-semibold underline" onClick={() => refetch?.()}>Try again</button>
            </Banner>
          </div>
        )}

        {lateUnread && (
          <div role="alert">
            <Banner tone="amber" className="mb-3.5">
              <b className="font-semibold">Cash that arrived after the close could not be read.</b> The closing below may be without it{ledger.isLocked ? '.' : ', so the day cannot be closed yet.'}{' '}
              <button type="button" className="font-semibold underline" onClick={() => refetch?.()}>Try again</button>
            </Banner>
          </div>
        )}

        {/* ── Balance tiles ─────────────────────────────────────────────────── */}
        <Tiles className="m-rise" style={{ '--i': 2 }}>
          <Tile label="Opening Balance" value={money(ledger.openingBal, cy)}
            sub={ledger.lateCash ? `${money(ledger.lateCash, cy, { signed: true, plus: true })} after close` : undefined} />
          <Tile label="Cash Receipts" tone="pos" value={money(ledger.cashIn, cy)}
            sub={`${ledger.txCount} transactions · bank: ${money(ledger.bankIn, cy)}`} />
          <Tile label="Cash Payments" tone="neg" value={money(ledger.cashOut, cy)}
            sub={`${ledger.expenseCount} expenses · bank purch: ${money(ledger.bankPurchPaid, cy)}`} />
          <Tile label="Closing Balance" tone={isDeficit ? 'deficit' : 'dark'}
            value={money(ledger.closingBal, cy, { signed: true })}
            sub={isDeficit ? 'Cash deficit' : ledger.isLocked ? 'Day closed' : 'Estimated'} />
        </Tiles>

        <div className="grid items-start gap-4 lg:grid-cols-[minmax(0,1fr)_330px]">

          {/* ── Transaction log ─────────────────────────────────────────────── */}
          <Box className="m-rise min-w-0" style={{ '--i': 3 }} title="Transaction Log" flush
            right={(
              <>
                <Badge tone="neutral">{ledger.txCount}</Badge>
                <span className="flex-1" />
                {!(isFuture && noRows) && (
                  <Badge tone={net >= 0 ? 'good' : 'bad'}>Net {money(net, cy, { signed: true, plus: true })}</Badge>
                )}
              </>
            )}>
            {!(isFuture && noRows) && (
              <Table wrapperClassName="border-t border-line">
                <TableHeader className="[&_th]:bg-tile [&_th]:whitespace-nowrap">
                  <tr>
                    <TableHead>Time</TableHead>
                    <TableHead>Description</TableHead>
                    <TableHead>Type</TableHead>
                    <TableHead>Method</TableHead>
                    <TableHead numeric>In (+)</TableHead>
                    <TableHead numeric>Out (−)</TableHead>
                    <TableHead numeric>Balance</TableHead>
                  </tr>
                </TableHeader>
                <TableBody>
                  {ledger.entries.map((tx, i) => {
                    const isCreditSale = tx.type === 'CREDIT_SALE';
                    const isIncome = tx.type === 'INCOME';
                    const pill = entryPill(tx);
                    return (
                      <TableRow key={tx.id || i} className={isCreditSale ? '[&>td]:text-mute' : ''}>
                        <TableCell className="whitespace-nowrap">{timeLabel(tx.createdAt) || '—'}</TableCell>
                        <TableCell className="max-w-[260px]">
                          <span className="flex items-center gap-1.5">
                            <b className="truncate font-tight font-semibold">{tx.title}</b>
                            {tx.voided && <Badge tone="warn" className="shrink-0">Voided</Badge>}
                          </span>
                          {tx.note && <small className="block truncate text-[12px] text-mute">{tx.note}</small>}
                        </TableCell>
                        <TableCell><Badge tone={pill.tone}>{pill.label}</Badge></TableCell>
                        <TableCell className="whitespace-nowrap">{methodLabel(tx.method)}</TableCell>
                        <TableCell numeric className="whitespace-nowrap">
                          {isIncome
                            ? <span className="text-good-text">+{money(tx.amount, cy)}</span>
                            : isCreditSale
                              ? <span className="text-faint">{money(tx.invoiceAmount ?? tx.amount, cy)}</span>
                              : <span className="text-faint">—</span>}
                        </TableCell>
                        <TableCell numeric className="whitespace-nowrap">
                          {!isIncome && !isCreditSale
                            ? <span className="text-bad-text">−{money(tx.amount, cy)}</span>
                            : <span className="text-faint">—</span>}
                        </TableCell>
                        <TableCell numeric className="whitespace-nowrap">
                          <span className={cn(tx.movesCash ? 'font-semibold' : 'text-mute', tx.runningBalance < 0 && 'text-bad-text')}>
                            {money(tx.runningBalance, cy, { signed: true })}
                          </span>
                        </TableCell>
                      </TableRow>
                    );
                  })}
                </TableBody>
              </Table>
            )}
            {noRows && (
              <div className="px-5 py-14 text-center">
                <div className="mx-auto mb-3 grid h-12 w-12 place-items-center rounded-[14px] bg-tile text-mute"><Receipt size={22} strokeWidth={1.8} /></div>
                <Eyebrow>No transactions for this date</Eyebrow>
              </div>
            )}
          </Box>

          {/* ── Rail ────────────────────────────────────────────────────────── */}
          <div className="m-rise grid gap-3" style={{ '--i': 4 }}>
            {failure && (
              <WriteFailure error={failure.error} noun={failure.noun}
                onReread={() => { setFailure(null); refetch?.(); }} />
            )}

            <Box title="Opening Balance" icon={Lock}>
              <div className="mb-3 border-b border-sep pb-3">
                <Line label="Opening" value={money(ledger.openingBal, cy)} />
                <LateLine cash={ledger.lateCash} words={lateWords(ledger.lateCash, lateBy, { ...lateSays, typed: ledger.hasOpening, locked: ledger.isLocked })} cy={cy} />
                <Line label="+ Cash Receipts" tone="good" value={money(ledger.cashIn, cy)} />
                <Line label="− Cash Payments" tone="bad" value={money(ledger.cashOut, cy)} />
                <Line label="= Closing" total big value={<span className={isDeficit ? 'text-bad-text' : ''}>{money(ledger.closingBal, cy, { signed: true })}</span>} />
              </div>

              {ledger.isLocked ? (
                <Banner tone="good">
                  <b className="font-semibold">Day Closed &amp; Locked</b><br />
                  {ledger.closedAt ? `Closed ${closedAtLabel(ledger.closedAt)} · No further edits allowed` : 'No further edits allowed'}
                </Banner>
              ) : canEdit ? (
                <div className="grid gap-2">
                  {/* A carried figure must never read as a counted one. */}
                  {noCarry && (
                    <Banner tone="amber" className="mb-0.5">
                      <span role="status">
                        {waitsBefore.sending
                          ? <>Sending {waitsBefore.what} of the days before. The cash carried forward is shown after that.</>
                          : <>The cash carried forward is not shown. Of the days before, not on the server yet: {waitsBefore.what}. Check your internet and try again, or count the drawer and enter it.{' '}
                            <button type="button" className="font-semibold underline" onClick={() => lookBetween(true)}>Try again</button></>}
                      </span>
                    </Banner>
                  )}
                  {ledger.carried && !ledger.hasOpening && (
                    <Banner tone="amber" className="mb-0.5">
                      <Eyebrow className="text-amber-text">Carried forward</Eyebrow><br />
                      {money(ledger.openingBal, cy)} — from the {ledger.carried.counted ? 'count' : 'closing'} on {dayLabel(ledger.carried.from)}{ledger.carried.moved ? ', plus every day since' : ''}.<br />
                      <small className="opacity-85">Nobody opened this day. Enter the counted amount to make it a real opening.</small>
                    </Banner>
                  )}
                  {ledger.carried && !ledger.hasOpening && (
                    <Button variant="outline" size="sm" className="w-full" onClick={handleUseCarried} disabled={isSaving || !waitsBefore}>
                      <ChevronRight /> {carriedLabel(ledger.carried)} ({money(ledger.carried.opening, cy)})
                    </Button>
                  )}
                  <AmountField cy={cy} placeholder="Enter opening amount" aria-label="Opening amount"
                    value={openingInput} onChange={e => setOpeningInput(e.target.value)}
                    onKeyDown={e => e.key === 'Enter' && handleSaveOpening()} />
                  <Button variant="dark" size="sm" className="w-full" onClick={handleSaveOpening} disabled={isSaving || !openingInput}>
                    {isSaving ? <RefreshCcw className="animate-spin" /> : <Save />} Save Opening Balance
                  </Button>
                </div>
              ) : (
                <Eyebrow className="block text-center">View-only</Eyebrow>
              )}
            </Box>

            <Box title="Cash breakdown">
              <Eyebrow className="mt-0.5 mb-1.5 block">Receipts</Eyebrow>
              <Line label="Cash Sales" tone={ledger.cashSales > 0 ? 'good' : 'plain'} value={money(ledger.cashSales, cy)} />
              <Line label="Bank / UPI Sales" tone={ledger.bankSales > 0 ? 'amber' : 'plain'} value={money(ledger.bankSales, cy)} />
              <Line label="Credit Sales" muted value={<>{money(ledger.creditSales, cy)} <em className="font-sans text-[11px] font-medium not-italic text-mute">(excl.)</em></>} />
              <Line label="Cash Collections" tone={ledger.cashCollect > 0 ? 'good' : 'plain'} value={money(ledger.cashCollect, cy)} />
              <Line label="Bank Collections" tone={ledger.bankCollect > 0 ? 'amber' : 'plain'} value={money(ledger.bankCollect, cy)} />
              <OpenLine label="Other cash in" tone="good" lines={ledger.otherIn} total={ledger.otherCashIn} cy={cy} />
              <Line label="Total Cash In" total tone="good" value={money(ledger.cashIn, cy)} />
              <Line label="+ Bank / UPI In" value={money(ledger.bankIn, cy)} />

              <Eyebrow className="mt-3.5 mb-1.5 block">Payments</Eyebrow>
              <Line label="Expenses" tone={ledger.totalExpenses > 0 ? 'bad' : 'plain'} value={money(ledger.totalExpenses, cy)} />
              <Line label="Purchase Payments" tone={ledger.totalPurchPaid > 0 ? 'amber' : 'plain'} value={money(ledger.totalPurchPaid, cy)} />
              {ledger.totalRefunds > 0 && <Line label="Refunds paid back" value={money(ledger.totalRefunds, cy)} />}
              {ledger.cashReversed > 0 && <Line label="Collections reversed (cash)" value={money(ledger.cashReversed, cy)} />}
              <OpenLine label="Other cash out" tone="bad" lines={ledger.otherOut} total={ledger.otherCashOut} cy={cy} />
              <Line label="Total Cash Out" total tone="bad" value={money(ledger.cashOut, cy)} />
              <Line label="+ Bank / UPI Purchases" value={money(ledger.bankPurchPaid, cy)} />
              {ledger.bankReversed > 0 && <Line label="+ Bank / UPI collections reversed" value={money(ledger.bankReversed, cy)} />}
            </Box>

            <Box title="Cash Reconciliation" icon={Banknote}
              right={savedLook && (
                <><span className="flex-1" /><Badge tone={savedLook.tone} className="px-[7px] py-0.5 text-[10.5px]"><Check size={10} /> Saved</Badge></>
              )}>
              <Line label="Book Balance" value={<span className={isDeficit ? 'text-bad-text' : ''}>{money(ledger.closingBal, cy)}</span>} />
              {ledger.isLocked ? (
                <>
                  <Line label="Counted" value={ledger.savedPhysicalCash != null ? money(ledger.savedPhysicalCash, cy) : '—'} />
                  <VarianceStrip look={savedLook} value={savedLook && !savedLook.exact ? varWords(savedLook, closedVerdict.variance) : null} />
                  {closedVerdict.closingWas != null && (
                    <p className="mt-1.5 text-[12px] text-mute">Book balance was {money(closedVerdict.closingWas, cy)} when this day was closed</p>
                  )}
                </>
              ) : (
                <>
                  <div className="mt-2 flex gap-2">
                    <AmountField cy={cy} className="min-w-0 flex-1" placeholder="Enter physical cash count" aria-label="Physical cash count"
                      value={physicalCash} onChange={e => setPhysicalCash(e.target.value)} />
                    {variance !== null && !isFuture && canEdit && (
                      <Button variant="outline" size="sm" className="h-10" disabled={closeHeld} onClick={handleSavePhysicalCash}><Save /> Save Count</Button>
                    )}
                  </div>
                  {lateUnread && <p className="mt-2 text-[12.5px] leading-[1.45] text-ink">{NO_DIFFERENCE}</p>}
                  <VarianceStrip look={countLook} value={varWords(countLook, variance)} />
                  {lateCountWords(variance) && <p className="mt-2 text-[12.5px] leading-[1.45] text-ink">{lateCountWords(variance)}</p>}
                </>
              )}
            </Box>

            {!ledger.isLocked && ledger.hasOpening && canEdit && !isFuture && (
              <Button size="lg" className="w-full" onClick={startClose} disabled={isClosing || closeHeld}>
                {isClosing || closeHeld ? <RefreshCcw className="animate-spin" /> : <Lock />} Close &amp; Lock Day
              </Button>
            )}
            {!ledger.isLocked && ledger.hasOpening && canEdit && !isFuture && closeHeld && longHold && (
              <p role="status" className="text-center text-[12px] text-mute">Reading the day again. You can close it when this finishes.</p>
            )}
            {ledger.isLocked && (
              <Banner tone="good" className="text-center"><b className="font-semibold">Day Closed</b></Banner>
            )}
          </div>
        </div>

        {/* ── Bank Reconciliation ───────────────────────────────────────────── */}
        <BankReconciliation className="m-rise mt-4" style={{ '--i': 5 }}
          tenantId={currentTenantId}
          currentUserId={currentUserId}
          selectedDate={selectedDate}
          daySales={ledger.sales}
          dayCollect={ledger.collect}
          dayExpenses={ledger.expenses}
          canEdit={canEdit}
        />

        {closeModal?.day === dayOnScreen && (
          <CloseDayDialog open
            date={selectedDate}
            closingBal={ledger.closingBal}
            cy={cy}
            initialPhysical={closeModal.pc === undefined ? physicalCash : String(closeModal.pc ?? '')}
            initialNote={closeModal.note}
            isClosing={isClosing || closeHeld}
            onCancel={() => setCloseModal(null)}
            notCounted={closeModal.cash}
            refusedBefore={closeModal.before}
            explain={lateCountWords}
            lateKept={lateKept}
            lateUnread={lateUnread}
            onConfirm={(pc, note) => confirmClose({ pc, note, count: closeModal.count, cash: closeModal.cash, before: closeModal.before })}
          />
        )}

        {notSent?.day === dayOnScreen && (
          <BillsNotSentDialog date={selectedDate} cy={cy} found={notSent.found} lateKept={lateKept} sending={notSent.sending} tried={notSent.tried}
            onSend={sendNow} onWait={() => ask(null)} onCloseAnyway={closeWithout} />
        )}

        {showReport && (
          <DailyLedgerDetail
            date={selectedDate}
            ledger={ledger}
            businessProfile={businessProfile}
            onClose={() => setShowReport(false)}
          />
        )}
      </>)}
    </div>
  );
};

export default DayBook;
