import React, { useMemo, useState, useEffect, useCallback, useRef } from 'react';
import { isStocked } from '../lib/productTypes';
import useRefetchOnFocus from '../hooks/useRefetchOnFocus';
import { useDashboardKpis, kpisJustRead } from '../hooks/useDashboardKpis';
import BannerCarousel from '../components/BannerCarousel';
import ExpiryAlertCard from '../components/ExpiryAlertCard';
import DashboardBackupNotice from '../components/backup/FreshBackupNotice';
import { useTenant } from '../context/TenantContext';
import { useAuth } from '../context/AuthContext';
import { supabase, invalidateRequestShare } from '../lib/supabase';
import { isElectron } from '../lib/offline/hookAdapter';
import { showsSyncControl } from '../lib/offline/mode';
import { useOffline } from '../context/OfflineContext';
import { useInventory } from '../hooks/useInventory';
import { useSales } from '../hooks/useSales';
import { usePurchases } from '../hooks/usePurchases';
import { useFinance } from '../hooks/useFinance';
import { usePeople } from '../hooks/usePeople';
import { SavedTag } from '../components/UpdatingState';
import { useStaffDues } from '../hooks/useStaffDues';
import { useOperations } from '../hooks/useOperations';
import { useAccounts } from '../hooks/useAccounts';
import { useOnline, useOnReconnect, useRefill } from '../hooks/useNeedsInternet';
import { NeedsInternetChip, NeedsInternetSub } from '../components/ui/NeedsInternet';
import { WORDS, readState, unavailable } from '../lib/needsInternet';
import {
  useWindowRows, useRecentRows, useDashboardBalances, useAfterFirstFigures,
  useHoldListReads, useReleaseListReads, useListsUpdating, useSavedFigure,
  useBusinessToday, useListAnswer,
} from '../hooks/useDashboardReads';
import { inFuture } from '../lib/dashboardSaved';
import { periodFetchWindows, expenseFetchWindows } from '../lib/dashboardWindow';
import { Check, Circle, X } from 'lucide-react';
import { useNavigate} from 'react-router-dom';
import usePlayOnce from '../components/motion/usePlayOnce';
import CountUp from '../components/motion/CountUp';
import SegmentedTabs from '../components/motion/SegmentedTabs';
import DailyRevenueTrendChart from '../components/DailyRevenueTrendChart';
import { Card, CardHeader, CardTitle, CardFooter } from '../components/ui/card';
import { Badge } from '../components/ui/badge';
import { Button } from '../components/ui/button';
import { Input } from '../components/ui/input';
import { Table, TableHeader, TableBody, TableRow, TableHead, TableCell } from '../components/ui/table';
import { FigureStrip, Figure, Eyebrow } from '../components/ui/FigureStrip';
import usePLRanged from '../components/reports/usePLRanged';
import { useTopSellingItems } from '../hooks/useTopSellingItems';
import { supplierOwedSummary } from '../lib/supplierOwed';
import { needsRestock, reorderLevel } from '../lib/stockLevels';
import { isCountableSale } from '../components/reports/reportUtils';
import { activeRoutesOf } from '../lib/vehiclesView';
import { weekBars, monthLines, cashVsCredit, moneyInOut, notCountedReason } from '../lib/dashboardCharts';
import {
  periodRange, sumInRange, inRange, deltaPct, deltaTone, formatDelta,
  spanLabel, setupSteps, isNewShop,
} from '../lib/dashboardFigures';
import {
  minutesOfDay, periodComparison, sumInPeriodComparison, periodComparisonWords,
} from '../lib/salesComparison';
import { DashboardQuickActions } from '../components/AppLayout';
import { formatShortDateTime, getAppTimezone, getAppLocale } from '../lib/utils';
import { realtimeEnabled } from '../lib/realtime';
import useGoneSupplierBills from '../hooks/useGoneSupplierBills';
import useSupplierBillsAnswer from '../hooks/useSupplierBillsAnswer';
import useDeskOwedKnown, { useDeskListKnown, useWholeCopy } from '../hooks/useDeskOwedKnown';
import { decoratedSupplierBills, goneSupplierBills } from '../lib/supplierView';
import { GoneNote, WarnBox } from '../components/suppliers/parts';
import {
 ResponsiveContainer,
 AreaChart,
 Area,
 LineChart,
 Line,
 XAxis,
 YAxis,
 CartesianGrid,
 Tooltip as RechartsTooltip,
 BarChart,
 Bar,
} from 'recharts';

// ── Chart pieces (outside Dashboard to avoid re-instantiation) ─────────────
// Web redesign look: hairline dashed grid, mute axis labels, dark tooltip,
// amber for this period, grey for the last. `playing` lets the entrance
// (line drawing itself, bars growing) run once per page open; after that a
// refresh redraws in place.
const AXIS_TICK = { fill: '#8A9099', fontSize: 11 };
const GRID = '#F0EFED';
const TOOLTIP = {
  contentStyle: { background: '#111418', border: 'none', borderRadius: 10, padding: '7px 11px', boxShadow: '0 8px 24px -8px rgba(17,20,24,0.4)' },
  labelStyle: { color: 'rgba(255,255,255,0.7)', fontSize: 12, marginBottom: 2 },
  itemStyle: { color: '#FFFFFF', fontSize: 12, fontWeight: 600, padding: 0 },
};
const kTick = (currencySymbol) => (val) => `${currencySymbol}${val > 999 ? (val/1000).toFixed(1) + 'k' : val}`;
const money = (currencySymbol) => (val, name) => [`${currencySymbol}${Number(val).toLocaleString('en-IN')}`, name];

const WeeklySalesBarChart = React.memo(({ data, currencySymbol, playing }) => (
  <ResponsiveContainer width="100%" height="100%">
    <BarChart data={data} margin={{ top: 6, right: 0, left: -14, bottom: 0}} barGap={3} barCategoryGap="24%">
      <CartesianGrid strokeDasharray="4 4" vertical={false} stroke={GRID} />
      <XAxis dataKey="name" axisLine={false} tickLine={false} tick={AXIS_TICK} />
      <YAxis axisLine={false} tickLine={false} tick={AXIS_TICK} tickFormatter={kTick(currencySymbol)} width={52} />
      <RechartsTooltip cursor={{ fill: 'rgba(17,20,24,0.03)'}} {...TOOLTIP} formatter={money(currencySymbol)} />
      <Bar dataKey="prev"  name="Last week" fill="#D9D8D5" radius={[4, 4, 1, 1]} maxBarSize={16}
        isAnimationActive={playing} animationBegin={200} animationDuration={280} animationEasing="ease-out" />
      <Bar dataKey="value" name="This week" fill="var(--color-amber)" radius={[4, 4, 1, 1]} maxBarSize={16}
        isAnimationActive={playing} animationBegin={230} animationDuration={280} animationEasing="ease-out" />
    </BarChart>
  </ResponsiveContainer>
));

const MonthlyComparisonAreaChart = React.memo(({ data, currencySymbol, playing, thisLabel, lastLabel }) => (
  <ResponsiveContainer width="100%" height="100%">
    <AreaChart data={data} margin={{ top: 6, right: 4, left: -14, bottom: 0}}>
      <defs>
        <linearGradient id="fillThisMonth" x1="0" y1="0" x2="0" y2="1">
          <stop offset="0%" stopColor="var(--color-amber)" stopOpacity={0.18}/>
          <stop offset="100%" stopColor="var(--color-amber)" stopOpacity={0}/>
        </linearGradient>
      </defs>
      <CartesianGrid strokeDasharray="4 4" vertical={false} stroke={GRID} />
      <XAxis dataKey="date" axisLine={false} tickLine={false} tick={AXIS_TICK} interval="preserveStartEnd" minTickGap={18} />
      <YAxis axisLine={false} tickLine={false} tick={AXIS_TICK} tickFormatter={kTick(currencySymbol)} width={52} />
      <RechartsTooltip {...TOOLTIP} formatter={money(currencySymbol)} labelFormatter={(d) => `Day ${d}`} />
      <Area type="monotone" dataKey="lastMonth" name={lastLabel} stroke="#B7BCC2" strokeWidth={1.5} strokeDasharray="4 4" fill="none"
        dot={false} isAnimationActive={false} />
      {/* Recharts draws a first-time Area by sweeping a clip from the left:
          the line draws itself, once, while `playing`. */}
      <Area type="monotone" dataKey="thisMonth" name={thisLabel} stroke="var(--color-amber)" strokeWidth={2.5} fillOpacity={1} fill="url(#fillThisMonth)"
        dot={false} activeDot={{ r: 4, stroke: '#fff', strokeWidth: 2 }}
        isAnimationActive={playing} animationBegin={220} animationDuration={560} animationEasing="ease-out" />
    </AreaChart>
  </ResponsiveContainer>
));

const MoneyInOutChart = React.memo(({ data, currencySymbol }) => (
  <ResponsiveContainer width="100%" height="100%">
    <LineChart data={data} margin={{ top: 6, right: 6, left: -14, bottom: 0}}>
      <CartesianGrid strokeDasharray="4 4" vertical={false} stroke={GRID} />
      <XAxis dataKey="date" axisLine={false} tickLine={false} tick={AXIS_TICK} tickFormatter={(v) => String(v).replace(/^\D+\s*/, '')} />
      <YAxis axisLine={false} tickLine={false} tick={AXIS_TICK} tickFormatter={kTick(currencySymbol)} width={52} />
      <RechartsTooltip {...TOOLTIP} formatter={money(currencySymbol)} />
      <Line type="monotone" dataKey="income" name="Sales" stroke="var(--color-good)" strokeWidth={2} dot={false} activeDot={{ r: 4, strokeWidth: 0 }} isAnimationActive={false} />
      <Line type="monotone" dataKey="expense" name="Expenses" stroke="var(--color-bad)" strokeWidth={2} dot={false} activeDot={{ r: 4, strokeWidth: 0 }} isAnimationActive={false} />
    </LineChart>
  </ResponsiveContainer>
));

// Legend chip used in card headers.
const Key = ({ swatch, dashed = false, children }) => (
  <span className="flex items-center gap-1.5 text-body whitespace-nowrap">
    {dashed
      ? <i className="block w-3.5 border-t-2 border-dashed border-faint" />
      : <i className="block size-2.5 rounded-[3px]" style={{ background: swatch }} />}
    {children}
  </span>
);

// Centred empty / waiting message inside a chart box.
const ChartNote = ({ children }) => (
  <div className="absolute inset-0 flex items-center justify-center text-center text-[13px] text-mute px-4">{children}</div>
);

// List row inside a dashboard card: text on the left, figure / actions on the right.
const ListRow = ({ left, right, onClick, className }) => {
  const cls = `flex items-center justify-between gap-3 py-[9px] border-t border-sep first:border-t-0 min-w-0${className ? ` ${className} rounded-md -mx-1.5 px-1.5` : ''}`;
  const body = (<><div className="min-w-0">{left}</div><div className="flex items-center gap-2 shrink-0">{right}</div></>);
  if (!onClick) return <div className={cls}>{body}</div>;
  return (
    <div role="button" tabIndex={0} onClick={onClick}
      onKeyDown={(e) => { if (e.target === e.currentTarget && (e.key === 'Enter' || e.key === ' ')) { e.preventDefault(); onClick(); } }}
      className={`${cls} cursor-pointer rounded-md -mx-1.5 px-1.5 transition-colors duration-(--dur-press) hover:bg-tile`}>
      {body}
    </div>
  );
};
const ListNote = ({ children }) => (
  <div className="h-full min-h-[120px] grid place-items-center px-4 text-center text-[13px] text-mute">{children}</div>
);
const Count = ({ tone = 'neutral', children }) => (
  <span className={`ml-2 align-[1px] rounded-pill px-2 py-0.5 font-tight text-[11.5px] font-semibold tabular-nums ${tone === 'warn' ? 'bg-amber-soft text-amber-text' : 'bg-well text-body'}`}>{children}</span>
);
const SeeAll = ({ onClick, children }) => (
  <button type="button" onClick={onClick} className="font-tight text-[13px] font-semibold text-amber-text hover:underline underline-offset-4">{children}</button>
);
// One line of the Operations card; `meter` draws the thin bar under the label.
const OpsRow = ({ label, sub, value, meter, onClick, className }) => (
  <ListRow onClick={onClick} className={className}
    left={<>
      <span className="block text-ink-2">{label}</span>
      {sub && <small className="block text-[12px] text-mute">{sub}</small>}
      {typeof meter === 'number' && (
        <span className="mt-1.5 block h-1.5 w-[120px] overflow-hidden rounded-pill bg-well" aria-hidden="true">
          <i className="block h-full rounded-pill bg-ink-2" style={{ width: `${Math.max(0, Math.min(100, meter))}%` }} />
        </span>
      )}
    </>}
    right={value} />
);

// Empty card body, as the mockup's new-shop state: a soft tile with a bold
// line, a quieter one, and sometimes a link to the thing that fills it.
const EmptyNote = ({ title, children, action, onAction, className = 'min-h-[150px]' }) => (
  <div className={`mt-2.5 grid place-items-center content-center gap-1.5 rounded-xl bg-tile p-2.5 text-center text-[13px] text-mute ${className}`}>
    <b className="font-tight text-[14px] font-semibold text-ink-2">{title}</b>
    {children && <span>{children}</span>}
    {action && <SeeAll onClick={onAction}>{action}</SeeAll>}
  </div>
);
// A part of the page whose read failed: says so, with a way to try again.
// Never a zero, which would read as "nothing happened".
const LoadFailed = ({ what, onRetry, reason, className = 'min-h-[150px]' }) => (
  <div role="alert" className={`mt-2.5 grid place-items-center content-center gap-1.5 rounded-xl bg-bad-soft/60 p-2.5 text-center text-[13px] text-bad-text ${className}`}>
    <b className="font-tight text-[14px] font-semibold">{what} could not be loaded</b>
    {reason && <span className="text-[12px]">{reason}</span>}
    {onRetry && <button type="button" onClick={onRetry} className="font-tight text-[13px] font-semibold underline underline-offset-4">Try again</button>}
  </div>
);
// `reason`: the server's own words, when a server figure failed.
const FailedSub = ({ reason, onRetry }) => (
  <span className="text-bad-text" title={reason || undefined}>Could not load{reason ? `: ${reason}` : ''}
    {onRetry && <button type="button" onClick={(e) => { e.stopPropagation(); onRetry(); }}
      className="ml-1.5 font-tight font-semibold underline underline-offset-2">Try again</button>}</span>
);

// Section heading over a row of figures: "FOR THE PERIOD  Today, compared with yesterday".
const FigHead = ({ title, meta }) => (
  <div className="flex flex-wrap items-center gap-2 mb-0.5">
    <Eyebrow className="text-ink-2">{title}</Eyebrow>
    {meta && <span className="text-[12.5px] text-mute">{meta}</span>}
  </div>
);

// Same thresholds as "Owed to you most": red over 5,000, amber 1,000 to 5,000, green below.
const owedTone = (n) => (n > 5000 ? 'bad' : n >= 1000 ? 'warn' : 'good');

const SETUP_HIDDEN_KEY = (tenantId) => `dashboard.setupHidden.${tenantId}`;
const readSetupHidden = (tenantId) => {
  try { return !!tenantId && window.localStorage.getItem(SETUP_HIDDEN_KEY(tenantId)) === '1'; } catch { return false; }
};

// "Set up your shop": progress, the five steps (ticked from real data), and
// a cross that hides it on this device.
const SetupGuide = ({ setup, onStep, onHide }) => (
  <section aria-label="Set up your shop"
    className="m-rise mb-[18px] grid grid-cols-[1fr_auto] md:grid-cols-[auto_1fr_auto] items-center gap-x-3.5 gap-y-3 rounded-[14px] border border-line px-4 py-3.5">
    <div>
      <b className="block font-tight text-[15px] font-semibold">Set up your shop</b>
      <small className="mt-1 flex items-center gap-2 text-[12.5px] text-body">
        <span role="progressbar" aria-label="Setup progress" aria-valuenow={setup.done} aria-valuemin={0} aria-valuemax={setup.total}
          className="block h-1.5 w-[72px] overflow-hidden rounded-pill bg-well">
          <i className="block h-full rounded-pill bg-amber" style={{ width: `${(setup.done / setup.total) * 100}%` }} />
        </span>
        {setup.done} of {setup.total} done
      </small>
    </div>
    <div className="col-span-2 md:col-span-1 row-start-2 md:row-start-auto flex flex-wrap gap-1.5">
      {setup.steps.map(st => (
        <button key={st.key} type="button" onClick={() => onStep(st)}
          aria-label={`${st.label}${st.done ? ', done' : ''}`}
          className={`m-press inline-flex items-center gap-[5px] whitespace-nowrap rounded-pill px-2.5 py-[5px] font-tight text-[12px] ${
            st.done ? 'bg-tile font-medium text-mute line-through'
              : st.next ? 'bg-amber-soft font-semibold text-amber-text'
              : 'bg-tile font-medium text-ink-2 hover:bg-well'}`}>
          {st.done
            ? <Check size={13} strokeWidth={2.2} className="text-good" aria-hidden="true" />
            : <Circle size={13} strokeWidth={2.2} aria-hidden="true" />}
          {st.label}
        </button>
      ))}
    </div>
    <button type="button" onClick={onHide} aria-label="Hide setup guide"
      className="m-press col-start-2 row-start-1 md:col-start-auto md:row-start-auto grid size-7 place-items-center rounded-full text-mute hover:bg-well">
      <X size={14} strokeWidth={2} />
    </button>
  </section>
);

// The Day Book is not read here any more: the cash tile used to fall back to
// its closing balance (or ₹0) when the accounts could not be read, which put
// a figure on screen that was not the cash balance. It says "Needs internet"
// or "Did not load" instead.
const FINANCE_LISTS = ['expenses'];
// The web Dashboard's narrow reads (hooks/useDashboardReads): only the columns
// the sums, the category chart and the recent list read.
// `note` is the column that holds what an expense was for. There is no
// `description` column: asking for one made every expenses read here fail.
const EXPENSE_COLS = 'id, date, created_at, amount, category, note';
const PURCHASE_COLS = 'id, date, created_at, total_amount';
const EXPENSE_READ = { columns: EXPENSE_COLS, numeric: ['amount'] };
const PURCHASE_READ = { columns: PURCHASE_COLS, numeric: ['total_amount'] };
const RECENT_EXPENSE_READ = { ...EXPENSE_READ, limit: 10 };
const PEOPLE_READ = { suppliers: false };
// The charts, lists and period sums come from this device's copy until re-read.
const LISTS_UPDATING = Object.freeze({ savedCopy: true, updating: true });
// The server's figure did not come; this one is added up in the browser.
const NOT_FROM_SERVER = Object.freeze({ savedCopy: true, error: true, note: 'Worked out on this device · could not update' });

const Dashboard = () => {
  // Entrance motion: blocks rise once per page open (CSS, .m-rise); charts
  // draw / grow once while this is true, then redraw in place on refresh.
  const playing = usePlayOnce();
  const { currentTenantId, businessProfile } = useTenant();
  const { currentUser } = useAuth();
  // Before every data hook below: the lists they re-read wait for the figures.
  useHoldListReads();
  const { products, inventoryBalances, refetch: refetchInventory, loading: invLoading, error: invError, freshness: invFresh } = useInventory(currentTenantId);
  const { sales, refetch: refetchSales, loading: salesLoading, error: salesError, freshness: salesFresh } = useSales(currentTenantId, { lean: true });

  // Web and desktop read the money figures differently. The desktop app keeps
  // the whole-table hooks: they read through its offline cache, so the
  // Dashboard still has figures with no connection. The web reads only what
  // the page shows: the period's rows (useWindowRows) and the two balances
  // from the server (useDashboardBalances). A hook given a null tenant reads
  // nothing, which is how each side switches the other's reads off.
  const desk = isElectron();
  const deskTenant = desk ? currentTenantId : null;
  const webTenant = desk ? null : currentTenantId;

  // Desktop: returns and supplier payments are read for "You owe": it is the
  // supplier ledger's closing balance (lib/supplierOwed), which needs both.
  const { purchases: deskPurchases, purchaseReturns, supplierPayments, waitingPayments, suppliers, refetch: refetchDeskPurchases, error: deskPurError, loading: deskPurLoading, freshness: deskPurFresh } = usePurchases(deskTenant);
  // Desktop: only the two lists this page reads.
  const { expenses: deskExpenses, refetch: refetchDeskFinance, loading: deskFinLoading, error: deskFinError } = useFinance(deskTenant, { only: FINANCE_LISTS });
  const { accounts, balances: accountBalances, error: accountsError, accountsUnread, unsettled: accountsUnsettled, ledgerError, ledgerLoading, refetch: refetchAccounts } = useAccounts(deskTenant);

  // Suppliers are not read here: You owe comes from the server (web) or from
  // usePurchases' own suppliers (desktop).
  const { clients, employees, users, refetch: refetchPeople, loading: peopleLoading, error: peopleError, freshness: peopleFresh } = usePeople(currentTenantId, PEOPLE_READ);
  // Whether the server has answered for each list yet. Until it has, an empty
  // one is "Loading", never "nobody owes you" or "No sales yet".
  const online = useOnline();
  const salesAns = useListAnswer('sales', currentTenantId, sales, { loading: salesLoading, freshness: salesFresh, online });
  const productsAns = useListAnswer('products', currentTenantId, products, { loading: invLoading, freshness: invFresh, online });
  const clientsAns = useListAnswer('clients', currentTenantId, clients, { loading: peopleLoading, freshness: peopleFresh, online });
  const staffAns = useListAnswer('employees', currentTenantId, employees, { loading: peopleLoading, freshness: peopleFresh, online });
  const usersAns = useListAnswer('users', currentTenantId, users, { loading: peopleLoading, freshness: peopleFresh, online });
  // Desktop: is each list behind a card known yet (hooks/useDeskOwedKnown)?
  // Until it is, the card shows no figure: an empty list is not ₹0.
  const whole = useWholeCopy(deskTenant, salesLoading || deskFinLoading || deskPurLoading || peopleLoading);
  const salesKnown = useDeskListKnown('sales', deskTenant, sales, { loading: salesLoading, online, whole });
  const expensesKnown = useDeskListKnown('expenses', deskTenant, deskExpenses, { loading: deskFinLoading, online, whole });
  const purchasesKnown = useDeskListKnown('purchases', deskTenant, deskPurchases, { loading: deskPurLoading, online, whole });
  const clientsKnown = useDeskListKnown('clients', deskTenant, clients, { loading: peopleLoading, online, whole });
  // Server-side KPI aggregation via Supabase RPC (replaces 7 client-side filters).
  // Shared with the side menu's low-stock count and the notifications
  // (useDashboardKpis), so all three read one answer and cannot disagree.
  const { data: kpiData, error: kpiError, forDate: kpiDate, fetchedAt: kpiFetchedAt, loading: kpiLoading, refetch: fetchKpis } = useDashboardKpis(currentTenantId);

  // Coming back to the page reads them again; an answer the menu got a moment
  // ago, with nothing saved since (the app just opened), is not asked twice.
  // A new day (page left open past midnight) reads them again too.
  const todayStr = useBusinessToday();
  useEffect(() => { if (!kpisJustRead(currentTenantId)) fetchKpis(); }, [fetchKpis, currentTenantId, todayStr]);

 const navigate = useNavigate();

 // ── The period ───────────────────────────────────────────────────────────
 const [datePreset, setDatePreset] = useState('Today');
 const [customRange, setCustomRange] = useState({ start: '', end: ''});

 // Business dates in the shop's timezone (lib/dashboardFigures). `range` is
 // null for all time. `cmp` is what it is compared with (owner decision: the
 // same time of day, as the phone): the period of equal length just before
 // it, its last day cut at the current time when `range` is still running,
 // so today compares with yesterday up to this time.
 const range = useMemo(() => periodRange(datePreset, todayStr, customRange), [datePreset, todayStr, customRange]);
 const tz = getAppTimezone();
 const nowMinutes = minutesOfDay(new Date(), tz) ?? 24 * 60;
 const cmp = useMemo(() => periodComparison(range, todayStr, nowMinutes), [range, todayStr, nowMinutes]);
 // get_pl_ranged works in whole days, so profit can only be compared when
 // the comparison is whole days. While the period is still running, its
 // pill waits for the end of the day rather than compare part with whole.
 const profitCmpWhole = !!cmp && !cmp.cutDate;

 // Web: the expenses and purchases the period sums need, not the whole books
 // (lib/dashboardWindow: the period, the one it is compared with, a day of
 // margin either side; expenses also the 7 days of "Money in and out").
 const periodWindows = useMemo(() => periodFetchWindows(range, cmp), [range, cmp]);
 const expenseWindows = useMemo(() => expenseFetchWindows(range, cmp, todayStr), [range, cmp, todayStr]);
 const winExpenses = useWindowRows(webTenant, 'expenses', expenseWindows, EXPENSE_READ);
 const winPurchases = useWindowRows(webTenant, 'purchases', periodWindows, PURCHASE_READ);
 // Web: Cash balance and You owe, worked out by the server.
 const serverBalances = useDashboardBalances(webTenant, todayStr);

 // One name for each list, whichever side read it. On the web a list is null
 // until its read for THIS period answers, and every figure from it waits.
 const expenses = desk ? deskExpenses : winExpenses.rows;
 const purchases = desk ? deskPurchases : winPurchases.rows;
 const finLoading = desk ? deskFinLoading : winExpenses.loading;
 const finError = desk ? deskFinError : winExpenses.error;
 const purError = desk ? deskPurError : winPurchases.error;
 const refetchFinance = desk ? refetchDeskFinance : winExpenses.refetch;
 const refetchPurchases = desk ? refetchDeskPurchases : winPurchases.refetch;

 // Profit: get_pl_ranged's gross_profit, the figure the Business report and
 // the P&L show (sales.totalCogs based, returns netted). Never worked out here.
 // All time has no window, so it reads from far enough back to cover the books.
 const plWindow = range || { start: '2000-01-01', end: todayStr };
 const plKey = `${plWindow.start}|${plWindow.end}`;
 const { pl: plRead, forKey: plFor, fetchedAt: plAt, loading: plLoading, error: plReadError, refetch: refetchPl } = usePLRanged(plWindow.start, plWindow.end);
 // Only the profit (or failure) of THIS period, never the last one's under a new label.
 const pl = plFor === plKey ? plRead : null;
 const plError = plFor === plKey ? plReadError : null;

 // Below the fold: the Operations card, salary dues (payroll-run, the heaviest
 // call here), top sellers and recent expenses start once the figures at the
 // top have answered (or after a limit), so they do not queue in front of them.
 // What they show is unchanged.
 const topReady = (!!kpiData || !!kpiError) && (desk || ((!finLoading || !!finError) && serverBalances.settled));
 const below = useAfterFirstFigures(topReady, desk ? 2000 : 8000);
 const belowTenant = below ? currentTenantId : null;
 useReleaseListReads(topReady && (!!pl || !!plError));
 // What staff are still owed this month, from attendance and pay runs.
 const staffDue = useStaffDues(desk ? currentTenantId : belowTenant, employees);
 const refetchStaffDue = staffDue.refetch;
 // Routes and the movement log only: vehicles, delivery invoices and stops
 // are the dispatch board's, three requests this page never read.
 const { routes, movementLog, movementError, movementLoading, refetchMovements, routesAnswer, refetch: refetchOps } = useOperations(belowTenant, { deliveries: false });
 // The desktop app works from its own copy, as before.
 const routesAns = desk && routesAnswer === 'failed' ? 'answered' : routesAnswer;
 // Web: "Recent transactions" needs only the newest expenses (the 10 newest
 // of sales and expenses together can only be among the 10 newest of each).
 const recentExp = useRecentRows(below ? webTenant : null, 'expenses', RECENT_EXPENSE_READ);
 const { refetch: refetchWinExpenses } = winExpenses;
 const { refetch: refetchWinPurchases } = winPurchases;
 const { refetch: refetchBalances } = serverBalances;
 const { refetch: refetchRecent } = recentExp;
 // Web: the unpaid bills of suppliers no longer listed, after the top figures.
 const webGone = useGoneSupplierBills(desk ? null : belowTenant, todayStr);
 const { refetch: refetchGone } = webGone;

 const { pl: priorPlRead, forKey: priorPlFor, error: priorPlReadError, refetch: refetchPriorPl } = usePLRanged(
   profitCmpWhole ? cmp.range.start : null, profitCmpWhole ? cmp.range.end : null);
 const priorPlNow = profitCmpWhole && priorPlFor === `${cmp.range.start}|${cmp.range.end}`;
 const priorPl = priorPlNow ? priorPlRead : null;
 const priorPlError = priorPlNow ? priorPlReadError : null;

 // Top-selling items for the same window (lib/topSelling, shared with Sales).
 const top = useTopSellingItems(belowTenant, range, { limit: 5 });
 const refetchTop = top.refetch;

  // The last answers, kept on this device for the next open (web only).
  const savedUser = desk ? null : (currentUser?.id ?? null);
  const kpiAt = kpiFetchedAt ? new Date(kpiFetchedAt).getTime() : null;   // when the server gave them
  const kpisToday = kpiDate === todayStr ? kpiData : null;
  const collections = useMemo(
    () => (kpiData && kpiData.outstanding_collections != null ? { total: kpiData.outstanding_collections } : null), [kpiData]);
  const savedKpis = useSavedFigure(savedUser, currentTenantId, 'kpis', todayStr, kpisToday, kpiAt, !!kpiError);
  const savedCollections = useSavedFigure(savedUser, currentTenantId, 'collections', 'now', collections, kpiAt, !!kpiError);
  const savedOwed = useSavedFigure(savedUser, currentTenantId, 'owed', 'now', serverBalances.owed, serverBalances.owedAt, !!serverBalances.owedError);
  const savedPl = useSavedFigure(savedUser, currentTenantId, 'pl', plKey, pl, plAt, !!plError);
  // The lists under the figures show this device's copy while they are read again.
  const listsUpdating = useListsUpdating();

  // The Refresh button: everything, from the server -- never a read that is
  // already in flight (lib/requestShare.js).
  const refetchAll = useCallback(() => {
    invalidateRequestShare();
    refetchInventory(); refetchSales(); refetchPurchases();
    refetchFinance(); refetchPeople(); refetchOps(); refetchStaffDue();
    fetchKpis(); refetchPl(); refetchPriorPl(); refetchTop();
    if (!desk) { refetchBalances(); refetchRecent(); refetchGone(); } else refetchAccounts();
  }, [desk, refetchInventory, refetchSales, refetchPurchases, refetchFinance, refetchPeople, refetchOps, refetchStaffDue, fetchKpis, refetchPl, refetchPriorPl, refetchTop, refetchBalances, refetchRecent, refetchGone, refetchAccounts]);

  // Back to the tab: inventory, sales, purchases, finance, people, operations
  // and staff dues each refresh themselves on focus (sales only what changed). This
  // used to re-run ALL of them as well, every time, which doubled every focus
  // refresh and turned the sales one back into a full download. Only the
  // figures with no focus refresh of their own are re-read here.
  // The web's narrow reads have no focus refresh of their own either: the
  // period rows and the server balances are read again here.
  const refetchUnwatched = useCallback(() => {
    fetchKpis(); refetchPl(); refetchPriorPl(); refetchTop();
    if (!desk) { refetchWinExpenses(); refetchWinPurchases(); refetchBalances(); refetchRecent(); refetchGone(); }
  }, [desk, fetchKpis, refetchPl, refetchPriorPl, refetchTop, refetchWinExpenses, refetchWinPurchases, refetchBalances, refetchRecent, refetchGone]);
  useRefetchOnFocus(refetchUnwatched, 15_000);

  // The internet came back: what the server has not answered is asked again by
  // itself. The lists go through the same limited lane (lib/readLane).
  const deskAskedAt = useRef(0);
  useOnReconnect(() => {
    // Desktop: only what could not be read. One return of the internet can
    // call this twice, before the first read has begun: asked once.
    if (desk) {
      if (Date.now() - deskAskedAt.current < 2000) return;
      deskAskedAt.current = Date.now();
      if (salesKnown === 'failed') refetchSales();
      if (expensesKnown === 'failed') refetchFinance();
      if (purchasesKnown === 'failed' || deskKnown === 'failed' || purError) refetchPurchases();
      if (clientsKnown === 'failed' || peopleError) refetchPeople();
      if (kpiError) fetchKpis();
      if (plError) refetchPl();
      if (priorPlError) refetchPriorPl();
      // A ledger that failed is read again by useAccounts itself.
      if (accountsUnread && !ledgerError && !ledgerLoading) refetchAccounts();
      return;
    }
    if (salesAns !== 'answered' || salesError) refetchSales();
    if (productsAns !== 'answered' || invError) refetchInventory();
    if ([clientsAns, staffAns, usersAns].some((a) => a !== 'answered') || peopleError) refetchPeople();
    if (kpiError || !kpiData) fetchKpis();
    if (plError) refetchPl();
    if (priorPlError) refetchPriorPl();
    if (finError) refetchFinance();
    if (purError) refetchPurchases();
    if (serverBalances.cashError || serverBalances.owedError) refetchBalances();
    if (top.error) refetchTop();
    if (recentExp.error) refetchRecent();
    if (routesAns === 'failed') refetchOps();
    if (staffDue.error) staffDue.retry();
  });

  // Realtime: auto-refresh dashboard when sales/expenses/payments change
  const refetchAllRef = useRef(refetchAll);
  useEffect(() => { refetchAllRef.current = refetchAll; }, [refetchAll]);

  // No Refresh button here on any surface: the top bar's one control does
  // that job. Desktop app (and a local-first web shop): when a Sync now
  // finishes, the figures are read again; auto-sync does not trigger this.
  // Any other browser: "Refresh now" in the top bar's menu re-reads the
  // shared lists, and each of this page's other reads (KPIs, balances, P&L,
  // top sellers...) re-reads itself through hooks/usePageRead, so a failure
  // comes back to the menu with the server's reason.
  const shell = showsSyncControl();
  const { onSyncNowDone } = useOffline();
  useEffect(() => {
    if (!shell || !onSyncNowDone) return undefined;
    return onSyncNowDone(() => refetchAllRef.current());
  }, [shell, onSyncNowDone]);
  useEffect(() => {
    if (!currentTenantId || isElectron()) return;
    let timer;
    const trigger = () => { clearTimeout(timer); timer = setTimeout(() => refetchAllRef.current(), 600); };
    // Realtime policy: see src/lib/realtime.js
    if (!realtimeEnabled('dashboard')) return;
    const ch = supabase.channel(`dashboard:${currentTenantId}`)
      .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'sales',           filter: `tenant_id=eq.${currentTenantId}` }, trigger)
      .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'expenses',        filter: `tenant_id=eq.${currentTenantId}` }, trigger)
      .on('postgres_changes', { event: 'INSERT', schema: 'public', table: 'client_payments', filter: `tenant_id=eq.${currentTenantId}` }, trigger)
      .subscribe();
    return () => { clearTimeout(timer); supabase.removeChannel(ch); };
  }, [currentTenantId]);

 // Period sums: the rule the Dashboard has always used (Σ amount of the rows
 // dated in the window); the window itself is now in the shop's timezone.
 const saleAmt = (s) => s.totalAmount || 0;
 const expAmt = (e) => e.amount || 0;
 const purAmt = (p) => p.total_cost || p.total_amount || 0;
 // Sales figures count only bills that count as revenue (reportUtils
 // isCountableSale: not voided, cancelled, failed or refunded) -- the rule
 // get_dashboard_kpis.today_sales uses since 20261230, so Today's server
 // figure and the pill under it, and every other period, agree.
 const countableSales = useMemo(() => (sales || []).filter(isCountableSale), [sales]);
 const rangeSales = useMemo(() => sumInRange(countableSales, range, saleAmt), [countableSales, range]);
 // null while the period's rows are still being read (web): a dash, not 0.
 const rangeExpenses = useMemo(() => (expenses ? sumInRange(expenses, range, expAmt) : null), [expenses, range]);
 const rangePurchases = useMemo(() => (purchases ? sumInRange(purchases, range, purAmt) : null), [purchases, range]);
 // The same sums over the previous period, for the comparison pills. Both
 // sides of a comparison use the same rows and the same rule.
 const priorSales = useMemo(() => (cmp ? sumInPeriodComparison(countableSales, cmp, tz, saleAmt) : null), [countableSales, cmp, tz]);
 const priorExpenses = useMemo(() => (cmp && expenses ? sumInPeriodComparison(expenses, cmp, tz, expAmt) : null), [expenses, cmp, tz]);
 const priorPurchases = useMemo(() => (cmp && purchases ? sumInPeriodComparison(purchases, cmp, tz, purAmt) : null), [purchases, cmp, tz]);

 // Cash balance needs the internet (approved offline-message boards B and E).
 // Desktop sums the accounts over a ledger read from the server; the web asks
 // get_account_balances. Either way a miss is a state, never a figure: no
 // fallback to the Day Book's closing balance, no ₹0.
 const deskCashError = ledgerError || (!(accounts || []).length
   ? accountsError || (whole ? null : accountsUnread) : null);
 const cashState = desk
   ? readState({ error: deskCashError, loading: ledgerLoading, online })
   : readState({ error: serverBalances.cashError ? { message: serverBalances.cashError } : null, online });
 const cashMissing = unavailable(cashState) || cashState === 'getting';
 const deskCashBalance = useMemo(() => {
   if (!desk || deskCashError || accountsUnsettled) return null;
   return (accounts || [])
     .filter(a => a.type !== 'LOAN')
     .reduce((sum, a) => sum + (accountBalances[a.id] || 0), 0);
 }, [desk, deskCashError, accountsUnsettled, accounts, accountBalances]);
 const currentCashBalance = desk ? deskCashBalance : (serverBalances.cash ? serverBalances.cash.value : null);
 const cashRefilled = useRefill(cashState, WORDS.cash.label);
 const retryCash = desk ? refetchAccounts : refetchBalances;

 // Stock turnover needs the movement log, which is online-only.
 const turnoverState = readState({ error: movementError, loading: movementLoading, online });
 const turnoverRefilled = useRefill(turnoverState, WORDS.turnover.label);

 const totalOutstanding = useMemo(
   () => (clients || []).reduce((sum, c) => sum + (c.outstanding_balance || 0), 0),
   [clients]
 );

 // "You owe": the supplier ledger's closing balance (lib/supplierOwed), the
 // same figure the Suppliers list and each supplier's ledger show.
 // Desktop works it out from its cached lists; the web reads the same
 // figure from get_supplier_owed. null until it answers (web), or while a list
 // it is worked out from has not come yet (desktop): never 0 for "not known".
 const deskKnown = useDeskOwedKnown(deskTenant, { purchases: deskPurchases, suppliers, purchaseReturns, supplierPayments, loading: deskPurLoading }, { online, whole });
 const deskOwed = useMemo(
   () => (desk && deskKnown === 'known' ? supplierOwedSummary(suppliers, { purchases: deskPurchases, purchaseReturns, supplierPayments, waitingPayments }) : null),
   [desk, deskKnown, suppliers, deskPurchases, purchaseReturns, supplierPayments, waitingPayments]);
 const owed = desk ? deskOwed : (serverBalances.owed || savedOwed?.value || null);
 const owedError = desk ? (deskPurError || (deskKnown === 'failed' ? 'not read yet' : null)) : serverBalances.owedError;
 const owing = owed ? owed.owing : [];

 // Unpaid bills of a supplier no longer listed are not in "You owe": said on
 // its card, by the Suppliers page's rule (lib/supplierView).
 // The Suppliers page's rule for both lists. The web figures come from their
 // own server reads (useGoneSupplierBills), which show nothing until read.
 const deskBuys = { purchases: deskPurchases, suppliers, loading: deskPurLoading, freshness: deskPurFresh };
 const deskAnswer = useSupplierBillsAnswer(deskTenant, deskBuys, deskBuys);
 const deskReady = desk && deskAnswer === 'answered' && !deskPurLoading && !deskPurError;
 const deskGone = useMemo(() => (!deskReady ? []
   : goneSupplierBills(decoratedSupplierBills({ suppliers, purchases: deskPurchases, today: todayStr }), suppliers)),
 [deskReady, suppliers, deskPurchases, todayStr]);
 const gone = desk ? deskGone : webGone.gone;

 // null until attendance and pay runs have been read: the tile shows a dash
 // rather than a 0 nobody checked.
 // Nor a 0 worked out for a staff list that has not arrived.
 const noStaffYet = !(employees || []).length && staffAns !== 'answered';
 const salariesPending = staffDue.ready && !noStaffYet ? staffDue.total : null;

 const lowStockProducts = useMemo(
   () => (products || []).filter(p => {
     // A service has no stock to run low on. It sits at 0 forever, so it
     // matched every threshold and arrived here with a Restock button
     // pointing at /purchases — for a tuition hour.
     if (!isStocked(p)) return false;
     const balances = (inventoryBalances || []).filter(b => b.product_id === p.id);
     const totalQty = balances.length > 0
       ? balances.reduce((s, b) => s + b.quantity, 0)
       : (p.stock ?? 0);
     // The one low-stock rule (lib/stockLevels): at or below the product's
     // own reorder level, low or out.
     return needsRestock(p, totalQty);
   }),
   [products, inventoryBalances]
 );
 const pendingSalaryAlerts = useMemo(
   () => staffDue.rows.filter(r => r.pending > 0),
   [staffDue.rows]
 );

 // Charts: the tiles' rules (lib/dashboardCharts): countable sales only, on
 // the shop's business day. A chart and a tile for the same day agree.
 const chart1Data = useMemo(() => weekBars(sales, todayStr), [sales, todayStr]);
 const chart2Data = useMemo(() => monthLines(sales, todayStr), [sales, todayStr]);
 const chart3Data = useMemo(() => cashVsCredit(sales, todayStr), [sales, todayStr]);

 const chart3Total = chart3Data.reduce((acc, curr) => acc + curr.value, 0);

 // Chart 4: Expenses by Category
 const chart4Data = useMemo(() => {
  const categories = {};
  (expenses || []).filter(e => inRange(e.date, range)).forEach(e => {
    categories[e.category] = (categories[e.category] || 0) + (e.amount || 0);
  });
  return Object.keys(categories).map(c => ({ name: c, value: categories[c]})).sort((a,b) => b.value - a.value);
}, [expenses, range]);

 // Recent Transactions. Web: the 10 newest expenses (read after the top
 // figures); desktop: every cached expense, as before.
 const recentExpenses = desk ? deskExpenses : recentExp.rows;
 const recentError = desk ? deskFinError : recentExp.error;
 const recentWaiting = !desk && !recentExp.rows && !recentExp.error;
 const recentTransactions = useMemo(() => {
 const txs = [];
 // Every bill is listed; one that does not count (voided, cancelled...) says
 // so, and is kept out of every sum above.
 (sales || []).forEach(s => {
   const why = notCountedReason(s);
   txs.push({ id: `sale-${s.id}`, time: s.date, type: 'Sale', desc: `Sale to ${s.customerName || 'Walk-in'}${why ? ` · ${why}` : ''}`, amount: s.totalAmount, isPositive: true });
 });
 (recentExpenses || []).forEach(e => txs.push({ id: `exp-${e.id}`, time: e.date, type: 'Expense', desc: e.note || e.description || e.category, amount: e.amount, isPositive: false}));
 return txs.sort((a, b) => (b.time > a.time ? 1 : b.time < a.time ? -1 : 0)).slice(0, 10);
}, [sales, recentExpenses]);

 const topDebtors = useMemo(() => {
 return (clients || [])
 .filter(c => (c.outstanding_balance || 0) > 0)
 .sort((a, b) => (b.outstanding_balance || 0) - (a.outstanding_balance || 0))
 .slice(0, 5);
}, [clients]);

 // Money in and out, last 7 days (lib/dashboardCharts).
 const chartData = useMemo(() => moneyInOut(sales, expenses, todayStr), [sales, expenses, todayStr]);
 const moneyInOutEmpty = chartData.every(d => !d.income && !d.expense);

 // Efficiency Metrics Calculation
 const efficiencyStats = useMemo(() => {
 const completedRoutes = (routes || []).filter(r => r.status === 'COMPLETED').length;
 const totalRoutes = (routes || []).length || 1;

  const totalStock = (products || []).reduce((sum, p) => {
    const productTotal = (inventoryBalances || []).filter(b => b.product_id === p.id).reduce((s, b) => s + b.quantity, 0);
    return sum + productTotal;
  }, 0) || 1;
 const totalMovedOut = (movementLog || []).filter(m => m.type === 'OUT').reduce((sum, m) => sum + (m.quantity || 0), 0);

 return [
 { label: 'Route coverage', value: Math.round((completedRoutes / totalRoutes) * 100)},
 { label: 'Stock turnover', value: Math.min(100, Math.round((totalMovedOut / totalStock) * 100)), turnover: true }
 ];
}, [routes, products, movementLog, inventoryBalances]);

 // ── Setup guide (new shop) ───────────────────────────────────────────────
 const [setupHidden, setSetupHidden] = useState(() => readSetupHidden(currentTenantId));
 useEffect(() => { setSetupHidden(readSetupHidden(currentTenantId)); }, [currentTenantId]);
 const hideSetup = () => {
   setSetupHidden(true);
   try { window.localStorage.setItem(SETUP_HIDDEN_KEY(currentTenantId), '1'); } catch { /* private window: hidden for this visit only */ }
 };
 const setup = useMemo(() => setupSteps({
   products, inventoryBalances, businessProfile,
   salesCount: (sales || []).length, usersCount: (users || []).length,
 }), [products, inventoryBalances, businessProfile, sales, users]);
 const hasAnySale = (sales || []).length > 0;
 const newShop = !salesLoading && !salesError && (hasAnySale || salesAns === 'answered') && isNewShop(sales, todayStr);
 // Only once what the steps read has loaded, so it never flashes "0 of 5".
 const setupReady = [salesAns, productsAns, usersAns].every((a) => a === 'answered') && !invLoading && !salesLoading && !peopleLoading && !invError && !salesError && !peopleError;
 const showSetup = setupReady && newShop && !setup.complete && !setupHidden;

 // ── Display helpers (wording and formatting only; no figure changes) ─────
 const sym = businessProfile?.currencySymbol || '₹';
 const fmtMoney = (n) => `${n < 0 ? '−' : ''}${sym}${Math.abs(Math.round(n)).toLocaleString('en-IN')}`;
 const RANGE_WORD = { 'Today': 'today', 'This Week': 'this week', 'This Month': 'this month', 'Last Month': 'last month', 'All Time': 'all time', 'Custom Range': 'in range' };
 const PRESET_LABEL = { 'Today': 'Today', 'This Week': 'This week', 'This Month': 'This month', 'Last Month': 'Last month', 'All Time': 'All time', 'Custom Range': range ? spanLabel(range) : 'All dates' };
 const rangeWord = (datePreset === 'Custom Range' && !range) ? 'all time' : (RANGE_WORD[datePreset] || '');
 const rangeTitle = rangeWord ? rangeWord.charAt(0).toUpperCase() + rangeWord.slice(1) : null;
 const words = periodComparisonWords(datePreset, range, cmp, PRESET_LABEL[datePreset]);
 const now = new Date();
 const nowMs = now.getTime();
 const thisMonthName = now.toLocaleString('en-IN', { month: 'long' });
 const lastMonthName = new Date(now.getFullYear(), now.getMonth() - 1, 1).toLocaleString('en-IN', { month: 'long' });
 // Counted from the loaded products by the one rule (lib/stockLevels,
 // needsRestock on the summed per-location balances). Since 20261230
 // get_dashboard_kpis.low_stock_items counts exactly this, so the fallback
 // used when the products could not be read is the same figure.
 // Running trips: the Vehicles screen's rule (ACTIVE or IN_TRANSIT), not
 // deleted -- what get_dashboard_kpis.active_trips counts since 20261230.
 const runningTrips = activeRoutesOf((routes || []).filter(r => !r.deleted_at)).length;
 const lowStockCount = invError ? (kpiData?.low_stock_items ?? 0) : lowStockProducts.length;
 const debtorCount = (clients || []).filter(c => (c.outstanding_balance || 0) > 0).length;
 const qtyOf = (item) => {
   const bal = (inventoryBalances || []).filter(b => b.product_id === item.id);
   return bal.length > 0 ? bal.reduce((s, b) => s + b.quantity, 0) : (item.stock ?? 0);
 };
 const LIST_ROWS = 5;
 const plural = (n, one, many = `${one}s`) => `${n} ${n === 1 ? one : many}`;

 // What an empty list shows until the server has answered for it: nothing is
 // claimed ("no sales yet") that nobody has checked. null once it has.
 const notYet = (ans, what, retry, className) => (
   ans === 'answered' ? null
     : ans === 'failed' ? <EmptyNote title={`${what} could not be updated`} className={className} action="Try again" onAction={retry}>Nothing is saved on this device to show here</EmptyNote>
     : <ListNote>Loading</ListNote>
 );
 const salesNotYet = (className) => notYet(salesAns, 'Sales', refetchSales, className);

 // A comparison under a period figure: the pill, then "vs yesterday".
 // `failed` is the previous period's read failing: say so, never a made-up 0%.
 const compareSub = ({ kind, pct, failed }) => {
   if (!cmp) return null;
   if (failed) return <><Badge tone="neutral">—</Badge><span className="text-mute">could not compare</span></>;
   if (typeof pct !== 'number') return <><Badge tone="neutral">—</Badge>nothing to compare yet</>;
   return <><Badge tone={deltaTone(kind, pct)}>{formatDelta(pct)}</Badge><span className="text-mute">{words.short}</span></>;
 };

 // Today's three sums come from get_dashboard_kpis, as before. The pill
 // compares the same client-side sums on both sides, so a figure is never
 // compared with one worked out a different way.
 // Until the server answers, a figure it gave earlier is shown from this
 // device, marked with when it was saved (lib/dashboardSaved). Web only; the
 // cash balance has no saved copy.
 const kpiNow = datePreset === 'Today' ? (kpisToday || savedKpis?.value) : null;
 const useKpi = !!kpiNow;
 const tagFor = (saved, updating = true) => (saved ? {
   savedCopy: true, updating, error: !updating, savedAt: inFuture(saved.at) ? null : saved.at,
   savedLabel: inFuture(saved.at) || new Date(saved.at).toDateString() === new Date().toDateString() ? undefined : formatShortDateTime(new Date(saved.at).toISOString()),
 } : null);
 // An answer already on screen, more than a minute old and being read again,
 // or whose re-read failed, is a saved one too (the rule of useFreshness).
 const oldTag = (at, loading, error) => (
   desk || !at || !(loading ? Math.abs(nowMs - at) > 60_000 : error) ? null : tagFor({ at }, !!loading));
 const kpiTag = datePreset !== 'Today' ? null
   : kpisToday ? oldTag(kpiAt, kpiLoading, kpiError) : tagFor(savedKpis);
 // No server figure for today: the sum of the rows, marked as that.
 const kpiFellBack = !desk && datePreset === 'Today' && !kpiNow && !!kpiError;
 // Web: this device's bills are not today's figure until the server has said
 // so, and an empty list still loading is not ₹0. A dash until then.
 const salesUnknown = !desk && ((datePreset === 'Today' && !kpiError) || (salesAns !== 'answered' && !hasAnySale));
 // Desktop: the lists under today's cards (hooks/useDeskOwedKnown).
 const notKnown = (k) => desk && k !== 'known';
 const salesValue = useKpi ? (kpiNow.today_sales ?? rangeSales) : (salesUnknown || notKnown(salesKnown) ? null : rangeSales);
 const expensesValue = useKpi ? (kpiNow.today_expenses ?? rangeExpenses) : notKnown(expensesKnown) ? null : rangeExpenses;
 const purchasesValue = useKpi ? (kpiNow.today_purchases ?? rangePurchases) : notKnown(purchasesKnown) ? null : rangePurchases;
 const plNow = pl || savedPl?.value || null;
 const profitValue = plNow ? Number(plNow.gross_profit || 0) : null;
 const priorProfit = priorPl ? Number(priorPl.gross_profit || 0) : null;

 const deskFailed = (k) => desk && !useKpi && k === 'failed';
 const periodFigures = [
   { key: 'sales', label: `Sales ${rangeWord}`, to: '/sales', count: true,
     value: salesError && !useKpi ? null : salesValue, failed: ((salesError || (salesAns === 'failed' && !hasAnySale)) && !useKpi) || deskFailed(salesKnown),
     onRetry: desk ? refetchSales : undefined,
     tag: kpiTag || (!desk && !useKpi && (kpiFellBack || salesAns === 'failed') ? NOT_FROM_SERVER : null),
     sub: (!hasAnySale && salesAns !== 'answered') || notKnown(salesKnown) ? null : compareSub({ kind: 'income', pct: salesError ? null : deltaPct(rangeSales, priorSales), failed: !!salesError }),
     cap: hasAnySale || salesAns !== 'answered' || notKnown(salesKnown) ? 'all bills, cash and credit' : 'your first sale shows here' },
   { key: 'profit', label: `Profit ${rangeWord}`, to: '/reports?tab=BUSINESS',
     value: plError ? null : profitValue, failed: !!plError, tag: pl ? oldTag(plAt, plLoading, false) : tagFor(savedPl),
     sub: plError || profitValue === null ? null
       : cmp && !profitCmpWhole ? <><Badge tone="neutral">—</Badge><span className="text-mute">compares at end of day</span></>
       : priorProfit === null && !priorPlError && !!cmp ? <><Badge tone="neutral">—</Badge><span className="text-mute">{words.short}</span></>
       : compareSub({ kind: 'income', pct: priorProfit === null ? null : deltaPct(profitValue, priorProfit), failed: !!priorPlError }),
     cap: 'Sales minus cost of goods' },
   { key: 'expenses', label: `Expenses ${rangeWord}`, to: '/expenses',
     value: finError && !useKpi ? null : expensesValue, failed: (!!finError && !useKpi) || deskFailed(expensesKnown), onRetry: desk ? refetchFinance : undefined, tag: kpiTag || (kpiFellBack ? NOT_FROM_SERVER : null),
     sub: notKnown(expensesKnown) ? null : compareSub({ kind: 'cost', pct: finError ? null : deltaPct(rangeExpenses, priorExpenses), failed: !!finError }),
     cap: 'shop running costs' },
   { key: 'purchases', label: `Purchases ${rangeWord}`, to: '/purchases',
     value: purError && !useKpi ? null : purchasesValue, failed: (!!purError && !useKpi) || deskFailed(purchasesKnown), onRetry: desk ? refetchPurchases : undefined, tag: kpiTag || (kpiFellBack ? NOT_FROM_SERVER : null),
     sub: notKnown(purchasesKnown) ? null : compareSub({ kind: 'neutral', pct: purError ? null : deltaPct(rangePurchases, priorPurchases), failed: !!purError }),
     cap: 'stock bought' },
 ];

 // Owed to you: get_dashboard_kpis.outstanding_collections, which is the
 // same sum as the clients list's (Σ outstanding_balance over this shop's
 // clients not deleted). The web shows only the server figure (a dash until
 // it answers); the desktop falls back to its cached clients when offline.
 const owedToYou = desk
   ? (kpiData?.outstanding_collections ?? (clientsKnown === 'known' ? totalOutstanding : null))
   : (kpiData?.outstanding_collections ?? savedCollections?.value.total ?? null);
 const owedToYouFailed = desk ? (!kpiData && (!!kpiError || !!peopleError || clientsKnown === 'failed')) : (!kpiData && !!kpiError);
 const balanceFigures = [
   // Clicking the tile still opens the Day Book, in every state.
   { key: 'cash', label: 'Cash balance', to: '/daybook',
     value: cashMissing ? null : currentCashBalance,
     ni: cashMissing ? cashState : null, niText: WORDS.cash.sub,
     niError: desk ? deskCashError : (serverBalances.cashError ? { message: serverBalances.cashError } : null),
     onRetry: retryCash, className: cashRefilled ? 'ni-refill' : undefined,
     sub: newShop && currentCashBalance === 0 ? 'add your opening cash' : 'all cash and bank' },
   { key: 'owed-to-you', label: 'Owed to you', to: '/clients',
     value: owedToYouFailed ? null : owedToYou, failed: owedToYouFailed,
     onRetry: desk ? () => { refetchPeople(); fetchKpis(); } : undefined, tag: kpiData ? oldTag(kpiAt, kpiLoading, kpiError) : tagFor(savedCollections),
     sub: debtorCount ? `from ${plural(debtorCount, 'client')}` : clientsAns !== 'answered' ? null : (newShop ? 'no credit sales yet' : 'nobody owes you') },
   { key: 'you-owe', label: 'You owe', to: '/suppliers',
     value: owedError || !owed ? null : owed.total, failed: !!owedError,
     reason: desk ? null : serverBalances.owedError, onRetry: desk ? refetchPurchases : undefined, tag: tagFor(savedOwed),
     sub: !owed ? null : owed.count ? `to ${plural(owed.count, 'supplier')}${owed.waiting > 0 ? `, after ${fmtMoney(owed.waiting)} waiting to send` : ''}` : owed.waiting > 0 ? `after ${fmtMoney(owed.waiting)} waiting to send` : (newShop ? 'no supplier bills yet' : 'nothing owed') },
   { key: 'salary', label: 'Salary pending', to: '/payroll',
     value: staffDue.error ? null : salariesPending, failed: !!staffDue.error,
     sub: (employees || []).length ? `for ${thisMonthName}` : noStaffYet ? null : 'no staff added' },
 ];

 const renderFigure = (m) => (
   <Figure key={m.key} label={m.label} className={m.className}
     onClick={() => m.to && navigate(m.to)}
     value={m.ni ? <NeedsInternetChip state={m.ni} />
       : m.value === null || m.value === undefined
       ? '—'
       : m.count ? <CountUp value={Math.round(m.value)} format={(n) => fmtMoney(n)} /> : fmtMoney(m.value)}
     sub={m.ni ? (m.ni === 'getting' ? m.sub : <NeedsInternetSub state={m.ni} text={m.niText} error={m.niError} onRetry={m.onRetry} />)
       : m.failed ? <FailedSub reason={m.reason} onRetry={m.onRetry} /> : m.tag && m.value != null ? <SavedTag f={m.tag} /> : m.sub}
     cap={m.cap} />
 );

 return (
 <div className="flex flex-col">
   {/* Quick actions sit in the top bar from lg; below that, here. */}
   <DashboardQuickActions className="lg:hidden mb-4" />

   {/* Owners only, and only when the server says no backup can be restored. */}
   <DashboardBackupNotice />

   {showSetup && (
     <SetupGuide setup={setup} onHide={hideSetup} onStep={(st) => navigate(st.to)} />
   )}

   {/* Announcement (left) and expiry alert (right). Each hides itself when
       there is nothing to say, and the row goes with them. */}
   <div className="m-rise grid grid-cols-1 lg:grid-cols-2 gap-3 mb-[18px] empty:hidden">
     <BannerCarousel />
     <ExpiryAlertCard />
   </div>

   {/* Date range (Refresh now is in the top bar's menu) */}
   <div className="m-rise flex flex-wrap items-center gap-2.5 mb-4" style={{ '--i': 1 }}>
     <div className="max-w-full overflow-x-auto no-scrollbar">
       <SegmentedTabs
         items={[
           { key: 'Today', label: 'Today' },
           { key: 'This Week', label: 'This week' },
           { key: 'This Month', label: 'This month' },
           { key: 'Last Month', label: 'Last month' },
           { key: 'All Time', label: 'All time' },
           { key: 'Custom Range', label: 'Custom' },
         ]}
         value={datePreset}
         onChange={setDatePreset}
         trackClass="bg-well"
         indicatorClass="bg-ink"
         activeClass="text-white"
         className="[&_button]:font-tight [&_button]:text-[13px] [&_button]:font-semibold [&_button]:px-[15px] [&_button:not([aria-selected=true])]:text-body"
       />
     </div>
     {listsUpdating && <SavedTag f={LISTS_UPDATING} />}
     {datePreset === 'Custom Range' && (
       <div className="flex items-center gap-2">
         <Input type="date" aria-label="From" value={customRange.start} onChange={e => setCustomRange({...customRange, start: e.target.value})} className="h-8 w-auto text-[12.5px]" />
         <span className="text-[12.5px] text-mute">to</span>
         <Input type="date" aria-label="To" value={customRange.end} onChange={e => setCustomRange({...customRange, end: e.target.value})} className="h-8 w-auto text-[12.5px]" />
       </div>
     )}
   </div>

   {/* For the period: four figures, each compared with the period before. */}
   <div className="m-rise" style={{ '--i': 2 }}>
     <FigHead title="For the period" meta={newShop && !hasAnySale ? PRESET_LABEL[datePreset] : words.heading} />
     <FigureStrip cols={4} className="mb-3.5">
       {periodFigures.map(renderFigure)}
     </FigureStrip>
   </div>
   {/* Right now: balances, the same whatever the date range. */}
   <div className="m-rise" style={{ '--i': 2 }}>
     <FigHead title="Right now" meta={newShop && !hasAnySale ? 'Balances' : 'Balances. These stay the same whatever date range you pick'} />
     <FigureStrip cols={4} className="mb-[22px]">
       {balanceFigures.map(renderFigure)}
     </FigureStrip>
   </div>

   {/* Charts, row 1 */}
   <div className="grid grid-cols-1 lg:grid-cols-[1.6fr_1fr] gap-5">
     <Card className="m-rise flex flex-col" style={{ '--i': 3 }}>
       <CardHeader title="Sales this month" aside={hasAnySale ? <><Key swatch="var(--color-amber)">{thisMonthName}</Key><Key dashed>{lastMonthName}</Key></> : null} />
       {salesError ? <LoadFailed what="Sales" onRetry={refetchSales} className="min-h-[200px]" />
       : chart2Data.reduce((s, d) => s + d.thisMonth + d.lastMonth, 0) === 0 ? (salesNotYet('min-h-[200px]') ||
         <EmptyNote title="No sales yet this month" className="min-h-[200px]"
           action={hasAnySale ? null : 'Make your first sale'} onAction={() => navigate('/sales')}>
           Your daily sales line starts after your first sale
         </EmptyNote>
       ) : (
         <div className="relative mt-3.5 h-[210px]">
           <MonthlyComparisonAreaChart data={chart2Data} currencySymbol={sym} playing={playing} thisLabel={thisMonthName} lastLabel={lastMonthName} />
         </div>
       )}
     </Card>
     <Card className="m-rise flex flex-col" style={{ '--i': 4 }}>
       <CardHeader title="Sales this week" aside={hasAnySale ? <><Key swatch="var(--color-amber)">This week</Key><Key swatch="#D9D8D5">Last week</Key></> : null} />
       {salesError ? <LoadFailed what="Sales" onRetry={refetchSales} className="min-h-[200px]" />
       : chart1Data.reduce((s, d) => s + d.value, 0) === 0 ? (salesNotYet('min-h-[200px]') ||
         <EmptyNote title="No sales this week yet" className="min-h-[200px]">This week and last week show side by side</EmptyNote>
       ) : (
         <div className="relative mt-3.5 h-[210px]">
           <WeeklySalesBarChart data={chart1Data} currencySymbol={sym} playing={playing} />
         </div>
       )}
     </Card>
   </div>

   {/* Charts, row 2 */}
   <div className="grid grid-cols-1 lg:grid-cols-[1.6fr_1fr] gap-5 mt-5">
     <DailyRevenueTrendChart sales={sales} emptyText={salesAns === 'answered' ? undefined : salesAns === 'failed' ? 'Sales could not be updated' : 'Loading'} today={todayStr} playing={playing} className="m-rise" style={{ '--i': 5 }} />
     <Card className="m-rise flex flex-col" style={{ '--i': 6 }}>
       <CardHeader title="How you were paid" aside="This month" />
       {salesError ? <LoadFailed what="Sales" onRetry={refetchSales} /> : chart3Total === 0 ? (salesNotYet() ||
         <>
           <div className="mt-2.5 font-tight text-[28px] font-semibold leading-tight tracking-[-0.02em] tabular-nums">{sym}0</div>
           <div className="flex h-2.5 overflow-hidden rounded-pill mt-4 mb-2 bg-well" aria-hidden="true" />
           <p className="text-[12.5px] text-mute">Cash and credit split shows after your first sale.</p>
         </>
       ) : (
         <>
           <div className="mt-2.5 font-tight text-[28px] font-semibold leading-tight tracking-[-0.02em] tabular-nums">{sym}{chart3Total.toLocaleString(getAppLocale())}</div>
           <div className="flex h-2.5 gap-[3px] overflow-hidden rounded-pill mt-4 mb-2" aria-hidden="true">
             <i className="block h-full rounded-pill bg-ink-2" style={{ width: `${(chart3Data[0].value / chart3Total) * 100}%` }} />
             <i className="block h-full rounded-pill bg-amber" style={{ width: `${(chart3Data[1].value / chart3Total) * 100}%` }} />
           </div>
           {chart3Data.map((d, i) => (
             <div key={d.name} className={`flex items-center justify-between gap-3 py-2.5 ${i ? 'border-t border-sep' : ''}`}>
               <span className="flex items-center gap-2 text-ink-2"><i className={`size-2 rounded-[2px] ${i ? 'bg-amber' : 'bg-ink-2'}`} />{i ? 'Credit sales' : 'Cash sales'}</span>
               <span className="font-tight tabular-nums">{sym}{d.value.toLocaleString(getAppLocale())} <span className="text-[12.5px] text-mute">{Math.round((d.value / chart3Total) * 100)}%</span></span>
             </div>
           ))}
           <p className="mt-2 text-[12.5px] text-mute">UPI, card and bank count with credit here, as they do today.</p>
         </>
       )}
     </Card>
   </div>

   {/* Row 3, two across: money in and out, expenses, top sellers, operations */}
   <div className="grid grid-cols-1 md:grid-cols-2 gap-5 mt-5">
     <Card className="m-rise flex flex-col" style={{ '--i': 7 }}>
       <CardHeader title="Money in and out" aside="Last 7 days" />
       {salesError || finError ? <LoadFailed what={salesError ? 'Sales' : 'Expenses'} onRetry={salesError ? refetchSales : refetchFinance} />
       : !expenses ? <ListNote>Loading</ListNote>
       : moneyInOutEmpty ? (salesNotYet() ||
         <EmptyNote title="No money in or out yet">Sales and expenses for the last 7 days</EmptyNote>
       ) : (
         <>
           <div className="flex gap-3.5 mt-2 text-[12.5px]"><Key swatch="var(--color-good)">Sales</Key><Key swatch="var(--color-bad)">Expenses</Key></div>
           <div className="relative mt-2.5 h-[170px]">
             <MoneyInOutChart data={chartData} currencySymbol={sym} />
           </div>
         </>
       )}
     </Card>

     <Card className="m-rise flex flex-col" style={{ '--i': 8 }}>
       <CardHeader title="Expenses by category" aside={rangeTitle} />
       {finError ? <LoadFailed what="Expenses" onRetry={refetchFinance} />
       : !expenses ? <ListNote>Loading</ListNote>
       : chart4Data.length === 0 ? (
         <EmptyNote title={`No expenses ${rangeWord}`} action="Record expense" onAction={() => navigate('/expenses?new=1')} />
       ) : (
         <>
           <div className="mt-2 max-h-[176px] overflow-y-auto">
             {chart4Data.map((c) => (
               <div key={c.name} className="grid grid-cols-[minmax(0,118px)_1fr_auto] items-center gap-2.5 py-[7px]">
                 <span className="truncate text-[13px] text-ink-2" title={c.name}>{c.name}</span>
                 <span className="h-2 overflow-hidden rounded-pill bg-well">
                   <i className="block h-full rounded-pill bg-bad/80" style={{ width: `${(c.value / chart4Data[0].value) * 100}%` }} />
                 </span>
                 <span className="text-right font-tight text-[13px] font-medium tabular-nums">{sym}{c.value.toLocaleString(getAppLocale())}</span>
               </div>
             ))}
           </div>
           <div className="flex justify-between pt-3 mt-1 border-t border-line font-tight text-[14px] font-semibold">
             <span>Total</span>
             <span className="tabular-nums">{sym}{chart4Data.reduce((t, c) => t + c.value, 0).toLocaleString(getAppLocale())}</span>
           </div>
         </>
       )}
     </Card>

     {/* Top-selling items: the same ranking as the Sales history's best
         sellers (lib/topSelling), for the period picked above. */}
     <Card className="m-rise flex flex-col" style={{ '--i': 8 }}>
       <CardHeader title="Top-selling items" aside={rangeTitle} />
       {top.error ? <LoadFailed what="Top-selling items" onRetry={refetchTop} />
       : (top.loading || !below) && top.rows.length === 0 ? <ListNote>Loading</ListNote>
       : top.rows.length === 0 ? (
         <EmptyNote title="No items sold yet">Your best sellers show here after a few sales</EmptyNote>
       ) : (
         <>
           <Table wrapperClassName="mt-1.5 flex-1" className="[&_th]:px-0 [&_td]:px-0 [&_th]:py-2 [&_td]:py-2">
             <TableHeader>
               <tr>
                 <TableHead>Item</TableHead>
                 <TableHead numeric className="!pl-3.5">Sold</TableHead>
                 <TableHead numeric className="!pl-3.5">Sales ↓</TableHead>
               </tr>
             </TableHeader>
             <TableBody>
               {top.rows.map(r => (
                 <TableRow key={r.key}>
                   <TableCell className="w-[62%]">
                     <div className="flex gap-2 text-ink-2 min-w-0">
                       <span className="w-[18px] shrink-0 font-tight text-[12px] font-semibold text-faint">{r.rank}</span>
                       <span className="truncate" title={r.name}>{r.name}</span>
                     </div>
                     <div className="ml-[26px] mt-1.5 h-1 overflow-hidden rounded-pill bg-well" aria-hidden="true">
                       <i className="block h-full rounded-pill bg-amber/75" style={{ width: `${r.share}%` }} />
                     </div>
                   </TableCell>
                   <TableCell numeric className="!pl-3.5">{r.qty.toLocaleString('en-IN')}</TableCell>
                   <TableCell numeric className="!pl-3.5">{fmtMoney(r.value)}</TableCell>
                 </TableRow>
               ))}
             </TableBody>
           </Table>
           <CardFooter>
             <span>Top {top.rows.length} of {plural(top.itemCount, 'item')} sold</span>
             <SeeAll onClick={() => navigate('/reports?tab=BUSINESS')}>See all in Reports</SeeAll>
           </CardFooter>
         </>
       )}
     </Card>

     <Card className="m-rise flex flex-col" style={{ '--i': 8 }}>
       <CardHeader title="Operations" />
       <div className="mt-1.5">
         <OpsRow label="Products" onClick={() => navigate('/inventory')}
           value={<b className="font-tight text-[16px] font-semibold tabular-nums">{kpiData?.total_products ?? ((products || []).length || (productsAns === 'answered' ? 0 : '…'))}</b>} />
         <OpsRow label="Low stock items" onClick={() => navigate('/inventory')}
           value={lowStockCount > 0 ? <Badge tone="warn">{lowStockCount} need attention</Badge> : !invError && productsAns !== 'answered' ? '…' : <Badge tone="good">All stocked</Badge>} />
         <OpsRow label="Active trips" sub={routes?.length ? `${routes.length} routes in all` : ({ answered: 'no routes yet', failed: 'Routes could not be updated' }[routesAns] || null)} onClick={() => navigate('/vehicles')}
           value={<b className="font-tight text-[16px] font-semibold tabular-nums">{kpiData?.active_trips ?? (routesAns === 'answered' || routes?.length ? runningTrips : routesAns === 'failed' ? '—' : '…')}</b>} />
         {efficiencyStats.map((stat) => {
           // Stock turnover offline or failed: a chip where the % was and no
           // meter bar (an empty bar reads as 0%). Still loading: no figure yet.
           const ni = stat.turnover && (unavailable(turnoverState) || turnoverState === 'getting') ? turnoverState : null;
           if (ni) {
             return (
               <OpsRow key={stat.label} label={stat.label}
                 sub={ni === 'getting' ? null : <NeedsInternetSub state={ni} text={WORDS.turnover.sub} error={movementError} onRetry={refetchMovements} />}
                 value={<NeedsInternetChip state={ni} size="row" />} />
             );
           }
           const waiting = stat.turnover ? turnoverState === 'loading' : (routesAns !== 'answered' && !routes?.length);
           return (
             <OpsRow key={stat.label} label={stat.label} className={stat.turnover && turnoverRefilled ? 'ni-refill' : undefined}
               meter={waiting ? undefined : stat.value}
               value={<b className={`font-tight text-[16px] font-semibold tabular-nums ${waiting ? 'text-faint' : ''}`}>{waiting ? (!stat.turnover && routesAns === 'failed' ? '—' : '…') : `${stat.value}%`}</b>} />
           );
         })}
       </div>
     </Card>
   </div>

   {/* Lists that need action, two across: 5 rows each, then "See all" */}
   <div className="grid grid-cols-1 md:grid-cols-2 gap-5 mt-5">
     <Card className="m-rise flex flex-col" style={{ '--i': 8 }}>
       <CardHeader><CardTitle>Reorder soon{lowStockCount > 0 && <Count tone="warn">{lowStockCount}</Count>}</CardTitle></CardHeader>
       {invError ? <LoadFailed what="Stock" onRetry={refetchInventory} /> : lowStockProducts.length === 0 ? (notYet(productsAns, 'Stock', refetchInventory) ||
         <EmptyNote title="Nothing to reorder">Every product is above its reorder level</EmptyNote>
       ) : (
         <div className="mt-1.5 flex-1">
           {lowStockProducts.slice(0, LIST_ROWS).map(item => {
             const qty = qtyOf(item);
             const min = reorderLevel(item);
             return (
               <ListRow key={item.id} onClick={() => navigate('/inventory')}
                 left={<><span className="block truncate text-ink-2">{item.name}</span><small className="block text-[12px] text-mute tabular-nums">{qty} in stock · reorder at {min}</small></>}
                 right={<>
                   {qty <= 0 && <Badge tone="bad">Out</Badge>}
                   <Button variant="secondary" size="xs" onClick={(e) => { e.stopPropagation(); navigate('/purchases'); }}>Restock</Button>
                 </>} />
             );
           })}
         </div>
       )}
       {!invError && lowStockProducts.length > 0 && (
         <CardFooter>
           <span>Showing {Math.min(LIST_ROWS, lowStockProducts.length)} of {lowStockProducts.length}</span>
           <SeeAll onClick={() => navigate('/inventory')}>See all in Inventory</SeeAll>
         </CardFooter>
       )}
     </Card>

     <Card className="m-rise flex flex-col" style={{ '--i': 8 }}>
       <CardHeader aside={staffDue.ready && pendingSalaryAlerts.length > LIST_ROWS ? <SeeAll onClick={() => navigate('/payroll')}>See all</SeeAll> : null}>
         <CardTitle>Staff pay due{pendingSalaryAlerts.length > 0 && <Count tone="warn">{pendingSalaryAlerts.length}</Count>}</CardTitle>
       </CardHeader>
       {staffDue.error ? (
         <LoadFailed what="Salary dues" onRetry={staffDue.retry} />
       ) : !(employees || []).length && !peopleLoading ? (notYet(staffAns, 'Staff', refetchPeople) ||
         <EmptyNote title="No staff yet" action="Invite staff" onAction={() => navigate('/users')} />
       ) : !staffDue.ready ? (
         <ListNote>Loading</ListNote>
       ) : pendingSalaryAlerts.length === 0 ? (
         <EmptyNote title="All salaries cleared" />
       ) : (
         <div className="mt-1.5 flex-1">
           {pendingSalaryAlerts.slice(0, LIST_ROWS).map(row => {
             const emp = row.employee;
             return (
               <ListRow key={emp.id}
                 left={<><span className="block truncate text-ink-2">{emp.name}</span><small className="block text-[12px] text-mute tabular-nums">
                   {row.dayRate ? `${row.daysWorked} day${row.daysWorked === 1 ? '' : 's'} × ${sym}${row.rate.toLocaleString('en-IN')}` : `Earned ${sym}${row.earned.toLocaleString('en-IN')}`} · paid {sym}{row.paid.toLocaleString('en-IN')}
                 </small></>}
                 right={<>
                   <span className="font-tight text-[13.5px] font-semibold tabular-nums">{sym}{row.pending.toLocaleString('en-IN')}</span>
                   <Button variant="secondary" size="xs" onClick={() => navigate('/payroll')}>Pay</Button>
                 </>} />
             );
           })}
         </div>
       )}
       {staffDue.ready && !staffDue.error && pendingSalaryAlerts.length > 0 && (
         <CardFooter>
           <span>Still to pay</span>
           <span className="font-tight text-[13.5px] font-semibold text-ink tabular-nums">{salariesPending === null ? '—' : `${sym}${Math.round(salariesPending).toLocaleString('en-IN')}`}</span>
         </CardFooter>
       )}
     </Card>

     <Card className="m-rise flex flex-col" style={{ '--i': 8 }}>
       {/* Client balances can be a saved copy (lib/tableStore): tagged until confirmed. */}
       <CardHeader title="Owed to you most" aside={peopleFresh?.savedCopy ? <SavedTag f={peopleFresh} /> : undefined} />
       {peopleError ? <LoadFailed what="Clients" onRetry={refetchPeople} /> : topDebtors.length === 0 ? (notYet(clientsAns, 'Clients', refetchPeople) ||
         <EmptyNote title="Nobody owes you money">Clients who buy on credit show here</EmptyNote>
       ) : (
         <div className="mt-1.5 flex-1">
           {topDebtors.map((client, idx) => {
             const out = client.outstanding_balance || 0;
             return (
               <ListRow key={client.id} onClick={() => navigate(`/clients?client=${client.id}`)}
                 left={<span className="flex items-center gap-2 min-w-0">
                   <span className="w-[18px] shrink-0 font-tight text-[12px] font-semibold text-faint">{idx + 1}</span>
                   <span className="truncate text-ink-2">{client.name}</span>
                 </span>}
                 right={<>
                   <Badge tone={owedTone(out)}>{fmtMoney(out)}</Badge>
                   <Button variant="secondary" size="xs" onClick={(e) => { e.stopPropagation(); navigate(`/clients?client=${client.id}`); }}>Collect</Button>
                 </>} />
             );
           })}
         </div>
       )}
       {!peopleError && topDebtors.length > 0 && (
         <CardFooter>
           <span>Top {topDebtors.length} of {plural(debtorCount, 'client')}</span>
           <SeeAll onClick={() => navigate('/clients')}>See all in Clients</SeeAll>
         </CardFooter>
       )}
     </Card>

     {/* You owe most: the Suppliers list's owed figure (lib/supplierOwed). */}
     <Card className="m-rise flex flex-col" style={{ '--i': 8 }}>
       <CardHeader title="You owe most" />
       {owedError ? <LoadFailed what="Supplier bills" onRetry={desk ? refetchPurchases : serverBalances.refetch} reason={desk ? null : serverBalances.owedError} />
       : !owed ? <ListNote>Loading</ListNote>
       : owing.length === 0 ? (
         <EmptyNote title="You don't owe any supplier">Purchases bought on credit show here</EmptyNote>
       ) : (
         <div className="mt-1.5 flex-1">
           {owing.slice(0, LIST_ROWS).map((s, idx) => (
             <ListRow key={s.id} onClick={() => navigate('/suppliers')}
               left={<span className="flex items-center gap-2 min-w-0">
                 <span className="w-[18px] shrink-0 font-tight text-[12px] font-semibold text-faint">{idx + 1}</span>
                 <span className="truncate text-ink-2">{s.name}</span>
               </span>}
               right={<>
                 <Badge tone={owedTone(s.owed)}>{fmtMoney(s.owed)}</Badge>
                 <Button variant="secondary" size="xs" onClick={(e) => { e.stopPropagation(); navigate('/suppliers'); }}>Pay</Button>
               </>} />
           ))}
         </div>
       )}
       {gone.length > 0 && <WarnBox className="mx-4 mb-3 mt-2"><GoneNote gone={gone} cur={businessProfile?.currencySymbol || '₹'} /></WarnBox>}
       {!owedError && owing.length > 0 && (
         <CardFooter>
           <span>Top {Math.min(LIST_ROWS, owing.length)} of {plural(owed.count, 'supplier')}</span>
           <SeeAll onClick={() => navigate('/suppliers')}>See all in Suppliers</SeeAll>
         </CardFooter>
       )}
     </Card>
   </div>

   {/* Recent transactions */}
   <Card className="m-rise mt-5 pb-2" style={{ '--i': 8 }}>
     <CardHeader title="Recent transactions" aside="Last 10" />
     {salesError || recentError ? <LoadFailed what={salesError ? 'Sales' : 'Expenses'} onRetry={salesError ? refetchSales : (desk ? refetchFinance : recentExp.refetch)} className="min-h-[110px]" />
     : recentWaiting ? <ListNote>Loading</ListNote>
     : recentTransactions.length === 0 ? (salesNotYet('min-h-[110px]') ||
       <EmptyNote title="No sales or expenses yet" className="min-h-[110px]">Your first sale will show here</EmptyNote>
     ) : (
       <Table wrapperClassName="mt-2" className="min-w-[560px]">
         <TableHeader>
           <tr>
             <TableHead className="pl-0">Time</TableHead>
             <TableHead>Type</TableHead>
             <TableHead>Description</TableHead>
             <TableHead numeric className="pr-0">Amount</TableHead>
           </tr>
         </TableHeader>
         <TableBody>
           {recentTransactions.map((tx) => (
             <TableRow key={tx.id}>
               <TableCell className="pl-0 whitespace-nowrap text-ink-2">{formatShortDateTime(tx.time) || '—'}</TableCell>
               <TableCell><Badge tone={tx.isPositive ? 'good' : 'bad'}>{tx.type}</Badge></TableCell>
               <TableCell className="text-ink-2">{tx.desc}</TableCell>
               <TableCell numeric className={`pr-0 font-semibold ${tx.isPositive ? 'text-good-text' : 'text-bad-text'}`}>
                 {tx.isPositive ? '+' : '−'}{sym}{Math.round(tx.amount || 0).toLocaleString('en-IN')}
               </TableCell>
             </TableRow>
           ))}
         </TableBody>
       </Table>
     )}
   </Card>
 </div>
 );
};

export default Dashboard;
