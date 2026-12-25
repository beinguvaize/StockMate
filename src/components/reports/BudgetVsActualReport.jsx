import React, { useMemo, useState, useEffect, useCallback } from 'react';
import { isCountableSale } from './reportUtils';
import useReportData from './useReportData';
import { loadError } from '../../lib/reportsView';
import { useTenant } from '../../context/TenantContext';
import useDateWindow from './useDateWindow';
import PremiumReportView from './PremiumReportView';
import { shopDayOf } from '../../lib/gstPeriod';
import { payrollWithMoney } from './salaryLines';
import { ReportButton } from './frame';
import { Eyebrow } from '../ui/FigureStrip';
import { Badge } from '../ui/badge';
import {
  TrendingUp, Calendar, Copy, Sparkles, Wallet,
  CheckCircle2, AlertTriangle, Edit3, Cloud,
} from 'lucide-react';
import { formatINR, round2 } from '../../utils/financialCalculations';
import {
  upsertBudgetLine, bulkUpsertBudget, copyBudget,
  recentPeriods, periodLabel,
} from '../../lib/budgetRepo';
import { migrateLocalBudgetsOnce } from '../../lib/budgetMigration';

/**
 * Budget vs Actual — Supabase-backed.
 *
 * Reads:
 *   - Actuals: sales / expenses / payroll (via useReportData, realtime)
 *   - Budgets: public.budgets table (via useReportData, realtime — tenant RLS)
 *
 * Writes (through budgetRepo):
 *   - upsertBudgetLine on inline edit
 *   - copyBudget for "Copy Last Month"
 *   - bulkUpsertBudget for "Suggest from 3-mo avg"
 *
 * One-time migration: on mount we drain any legacy localStorage budget
 * entries into the Supabase table, then clear them.
 */

// The month of the row's shop day: a plain date is that day wherever the
// browser is.
const monthKey = (date) => shopDayOf(date).slice(0, 7) || null;

const classifyVariance = (budget, actual, type) => {
  if (!budget || budget <= 0) return { status: 'NO_BUDGET', color: 'gray' };
  const pct = ((actual - budget) / budget) * 100;

  if (type === 'EXPENSE') {
    if (pct <= -5) return { status: 'UNDER',    color: 'emerald', pct };
    if (pct <= 5)  return { status: 'ON_TRACK', color: 'indigo',  pct };
    if (pct <= 15) return { status: 'WATCH',    color: 'amber',   pct };
    return             { status: 'OVER',     color: 'rose',    pct };
  }
  // REVENUE — direction flips
  if (pct >= 5)   return { status: 'AHEAD',    color: 'emerald', pct };
  if (pct >= -5)  return { status: 'ON_TRACK', color: 'indigo',  pct };
  if (pct >= -15) return { status: 'WATCH',    color: 'amber',   pct };
  return              { status: 'BEHIND',   color: 'rose',    pct };
};

const STATUS_LABELS = {
  UNDER:     'Under Budget',
  OVER:      'Over Budget',
  AHEAD:     'Ahead of Plan',
  BEHIND:    'Behind Plan',
  ON_TRACK:  'On Track',
  WATCH:     'Watch',
  NO_BUDGET: 'No Budget',
};

const BADGE_CLS = {
  emerald: 'bg-good-soft text-good-text border-good-soft',
  rose:    'bg-bad-soft text-bad-text border-bad-soft',
  amber:   'bg-accent-signature/10 text-amber-text border-accent-signature/25',
  indigo:  'bg-accent-signature/10 text-amber-text border-accent-signature/25',
  gray:    'bg-muted text-body border-border',
};

const BudgetVsActualReport = () => {
  const { currentTenantId } = useTenant();
  // This calendar year (from 1 January) by default. These queries were previously
  // unfiltered and read the whole table on every load.
  const win = useDateWindow('YEAR');
  const periods = useMemo(() => recentPeriods(12), []);
  const [period, setPeriod] = useState(periods[0]);
  const [migrated, setMigrated] = useState(false);

  // --- Pull actuals ---
  const { data: salesRaw,    loading: l1, error: rdErr1, refetch: rdRe1 } = useReportData({ table: 'sales',    select: 'totalAmount, date, voided_at, status, paymentStatus',      dateColumn: 'date', filters: win.filters });
  // Voided and cancelled sales are not revenue and were being counted here.
  const sales = useMemo(() => (salesRaw || []).filter(isCountableSale), [salesRaw]);
  const { data: expenses, loading: l2, error: rdErr2, refetch: rdRe2 } = useReportData({ table: 'expenses', select: 'amount, category, date', dateColumn: 'date', filters: win.filters });
  const { data: payroll,  loading: l3, error: rdErr3, refetch: rdRe3 } = useReportData({ table: 'payroll',  select: 'amount, processed_at',   dateColumn: 'processed_at', filters: win.filters });

  // --- Pull budget rows straight from Supabase with realtime subscription.
  // useReportData handles tenant RLS and the realtime channel for us.
  const { data: budgetRows, loading: l4, refetch: refetchBudgets, error: rdErr4 } = useReportData({
    table: 'budgets',
    select: 'id, period, category, amount, type',
  });

  const loading = l1 || l2 || l3 || l4;

  // --- Drain localStorage budgets into Supabase once on mount ---
  useEffect(() => {
    if (migrated) return;
    migrateLocalBudgetsOnce().then((moved) => {
      if (moved > 0) refetchBudgets();
      setMigrated(true);
    });
  }, [migrated, refetchBudgets]);

  // --- Index budgets by period → category ---
  const budgetsByPeriod = useMemo(() => {
    const map = {};
    (budgetRows || []).forEach((r) => {
      const p = r.period;
      if (!map[p]) map[p] = {};
      map[p][r.category] = { id: r.id, amount: Number(r.amount) || 0, type: r.type };
    });
    return map;
  }, [budgetRows]);

  const budget = budgetsByPeriod[period] || {};

  // --- Bucket actuals by YYYY-MM & category ---
  const actualsByMonth = useMemo(() => {
    const map = {};
    const touch = (m) => {
      if (!map[m]) map[m] = { expense: {}, revenue: {} };
      return map[m];
    };
    sales.forEach((s) => {
      const m = monthKey(s.date); if (!m) return;
      const b = touch(m);
      b.revenue['Sales'] = (b.revenue['Sales'] || 0) + (Number(s.totalAmount) || 0);
    });
    expenses.forEach((e) => {
      const m = monthKey(e.date); if (!m) return;
      const cat = (e.category || 'GENERAL').toUpperCase();
      const b = touch(m);
      b.expense[cat] = (b.expense[cat] || 0) + (Number(e.amount) || 0);
    });
    payrollWithMoney(payroll).forEach((p) => {
      const m = monthKey(p.processed_at); if (!m) return;
      const b = touch(m);
      b.expense['PAYROLL'] = (b.expense['PAYROLL'] || 0) + (Number(p.amount) || 0);
    });
    return map;
  }, [sales, expenses, payroll]);

  const monthActuals = actualsByMonth[period] || { expense: {}, revenue: {} };

  // --- Category sets (union of budget + actuals) ---
  const expenseCategories = useMemo(() => {
    const set = new Set([
      ...Object.keys(monthActuals.expense || {}),
      ...Object.keys(budget).filter((k) => budget[k].type === 'EXPENSE'),
    ]);
    return Array.from(set).sort();
  }, [monthActuals, budget]);

  const revenueCategories = useMemo(() => {
    const set = new Set([
      ...Object.keys(monthActuals.revenue || {}),
      ...Object.keys(budget).filter((k) => budget[k].type === 'REVENUE'),
    ]);
    if (set.size === 0) set.add('Sales');
    return Array.from(set).sort();
  }, [monthActuals, budget]);

  const buildRow = (category, type) => {
    const actual = type === 'EXPENSE'
      ? (monthActuals.expense?.[category] || 0)
      : (monthActuals.revenue?.[category] || 0);
    const budgeted = budget[category]?.amount || 0;
    const variance = round2(actual - budgeted);
    const v = classifyVariance(budgeted, actual, type);
    return {
      id: `${type}-${category}`,
      category,
      type,
      budget: round2(budgeted),
      actual: round2(actual),
      variance,
      variancePct: v.pct ?? 0,
      status: v.status,
      statusColor: v.color,
      utilization: budgeted > 0 ? round2((actual / budgeted) * 100) : 0,
    };
  };

  const expenseRowsData = useMemo(
    () => expenseCategories.map((c) => buildRow(c, 'EXPENSE')),
    [expenseCategories, budget, monthActuals]
  );
  const revenueRowsData = useMemo(
    () => revenueCategories.map((c) => buildRow(c, 'REVENUE')),
    [revenueCategories, budget, monthActuals]
  );

  // --- Totals / KPIs ---
  const totals = useMemo(() => {
    const expBudget = expenseRowsData.reduce((a, r) => a + r.budget, 0);
    const expActual = expenseRowsData.reduce((a, r) => a + r.actual, 0);
    const revBudget = revenueRowsData.reduce((a, r) => a + r.budget, 0);
    const revActual = revenueRowsData.reduce((a, r) => a + r.actual, 0);

    const onTrack = [...expenseRowsData, ...revenueRowsData].filter(
      (r) => r.status === 'ON_TRACK' || r.status === 'UNDER' || r.status === 'AHEAD'
    ).length;

    return {
      expBudget: round2(expBudget),
      expActual: round2(expActual),
      expVariance: round2(expActual - expBudget),
      revBudget: round2(revBudget),
      revActual: round2(revActual),
      revVariance: round2(revActual - revBudget),
      plannedProfit: round2(revBudget - expBudget),
      actualProfit: round2(revActual - expActual),
      onTrack,
      totalLines: expenseRowsData.length + revenueRowsData.length,
    };
  }, [expenseRowsData, revenueRowsData]);

  // --- Handlers (all go through Supabase; realtime channel refreshes the UI) ---
  const handleBudgetChange = useCallback(async (category, type, value) => {
    await upsertBudgetLine(currentTenantId, period, category, value, type);
    refetchBudgets();
  }, [currentTenantId, period, refetchBudgets]);

  const handleCopyLastMonth = useCallback(async () => {
    const idx = periods.indexOf(period);
    const prev = periods[idx + 1];
    if (!prev) return;
    await copyBudget(currentTenantId, prev, period);
    refetchBudgets();
  }, [currentTenantId, period, periods, refetchBudgets]);

  const handleSuggestAvg = useCallback(async () => {
    const idx = periods.indexOf(period);
    const sample = periods.slice(idx + 1, idx + 4);
    if (sample.length === 0) return;

    const sums = {};
    sample.forEach((p) => {
      const b = actualsByMonth[p];
      if (!b) return;
      Object.entries(b.expense || {}).forEach(([cat, amt]) => {
        if (!sums[cat]) sums[cat] = { total: 0, type: 'EXPENSE' };
        sums[cat].total += amt;
      });
      Object.entries(b.revenue || {}).forEach(([cat, amt]) => {
        if (!sums[cat]) sums[cat] = { total: 0, type: 'REVENUE' };
        sums[cat].total += amt;
      });
    });

    const entries = Object.entries(sums).map(([category, v]) => ({
      category,
      amount: v.total / sample.length,
      type: v.type,
    }));

    await bulkUpsertBudget(currentTenantId, period, entries);
    refetchBudgets();
  }, [currentTenantId, period, periods, actualsByMonth, refetchBudgets]);

  // --- KPIs ---
  const kpis = useMemo(() => ([
    {
      id: 'revVar', label: 'Revenue vs Plan', value: totals.revVariance,
      trend: totals.revBudget > 0 ? Math.abs((totals.revVariance / totals.revBudget) * 100).toFixed(1) : 0,
      trendDir: totals.revVariance >= 0 ? 'up' : 'down',
      color: totals.revVariance >= 0 ? 'emerald' : 'rose',
      chartData: [{ value: totals.revBudget }, { value: totals.revActual }],
    },
    {
      id: 'expVar', label: 'Expense vs Plan', value: totals.expVariance,
      trend: totals.expBudget > 0 ? Math.abs((totals.expVariance / totals.expBudget) * 100).toFixed(1) : 0,
      trendDir: totals.expVariance <= 0 ? 'up' : 'down',
      color: totals.expVariance <= 0 ? 'emerald' : 'rose',
      chartData: [{ value: totals.expBudget }, { value: totals.expActual }],
    },
    {
      id: 'profit', label: 'Profit vs Plan', value: totals.actualProfit,
      trend: totals.plannedProfit !== 0
        ? (((totals.actualProfit - totals.plannedProfit) / Math.abs(totals.plannedProfit)) * 100).toFixed(1)
        : 0,
      trendDir: totals.actualProfit >= totals.plannedProfit ? 'up' : 'down',
      color: totals.actualProfit >= 0 ? 'emerald' : 'rose',
      chartData: [{ value: totals.plannedProfit }, { value: totals.actualProfit }],
    },
    {
      id: 'onTrack', label: 'Lines On-Track',
      value: `${totals.onTrack}/${totals.totalLines || 0}`,
      trend: totals.totalLines > 0 ? ((totals.onTrack / totals.totalLines) * 100).toFixed(0) : 0,
      trendDir: 'up',
      color: 'indigo',
      chartData: [{ value: totals.onTrack }, { value: totals.totalLines - totals.onTrack }],
    },
  ]), [totals]);

  // --- Inline-editable budget cell ---
  const BudgetInput = ({ row }) => {
    const [local, setLocal] = useState(row.budget || '');
    const [saving, setSaving] = useState(false);
    useEffect(() => { setLocal(row.budget || ''); }, [row.budget]);

    return (
      <div className="flex items-center justify-end gap-1">
        <span className="text-[11.5px] text-body">₹</span>
        <input
          type="number"
          inputMode="decimal"
          min="0"
          step="100"
          value={local}
          onChange={(e) => setLocal(e.target.value)}
          disabled={saving}
          onBlur={async () => {
            const next = Number(local);
            if (Number.isFinite(next) && next !== row.budget) {
              setSaving(true);
              await handleBudgetChange(row.category, row.type, next);
              setSaving(false);
            }
          }}
          onKeyDown={(e) => { if (e.key === 'Enter') e.currentTarget.blur(); }}
          placeholder="—"
          className={`w-28 px-2 py-1 text-right text-[12px] font-semibold text-ink bg-surface/70 border border-black/10 rounded-md focus:outline-none focus:border-accent-signature focus:bg-surface transition-all ${saving ? 'opacity-50' : ''}`}
        />
      </div>
    );
  };

  const makeColumns = (type) => ([
    {
      key: 'category', label: 'Category', width: 220, sortable: true,
      render: (val) => (
        <span className="font-semibold text-ink uppercase tracking-tight text-[12px]">
          {val}
        </span>
      ),
    },
    {
      key: 'budget', label: 'Budget', type: 'currency', align: 'right', sortable: true, width: 180,
      render: (_, row) => <BudgetInput row={row} />,
    },
    {
      key: 'actual', label: 'Actual', type: 'currency', align: 'right', sortable: true, width: 160,
      render: (val) => <span className="font-semibold text-ink">{formatINR(val)}</span>,
    },
    {
      key: 'variance', label: 'Variance', type: 'currency', align: 'right', sortable: true, width: 160,
      render: (val, row) => {
        const good = (row.type === 'EXPENSE' && val <= 0) || (row.type === 'REVENUE' && val >= 0);
        const cls = row.budget === 0 ? 'text-body' : good ? 'text-good-text' : 'text-bad-text';
        const prefix = val > 0 ? '+' : '';
        return <span className={`font-semibold ${cls}`}>{prefix}{formatINR(val)}</span>;
      },
    },
    {
      key: 'variancePct', label: 'Δ %', align: 'right', sortable: true, width: 100,
      render: (val, row) => {
        if (!row.budget) return <span className="text-body">—</span>;
        if (val == null) return <span className="text-body">—</span>;
        const good = (row.type === 'EXPENSE' && val <= 0) || (row.type === 'REVENUE' && val >= 0);
        const cls = good ? 'text-good-text' : 'text-bad-text';
        const prefix = val > 0 ? '+' : '';
        return <span className={`font-semibold ${cls}`}>{prefix}{(val ?? 0).toFixed(1)}%</span>;
      },
    },
    {
      key: 'status', label: 'Status', width: 150,
      render: (val, row) => (
        <span className={`inline-flex items-center gap-1.5 px-2.5 py-1 rounded-full text-[12px] font-semibold uppercase tracking-[0.07em] border ${BADGE_CLS[row.statusColor] || BADGE_CLS.gray}`}>
          {val === 'OVER' || val === 'BEHIND' ? <AlertTriangle size={10} /> :
           val === 'ON_TRACK' || val === 'UNDER' || val === 'AHEAD' ? <CheckCircle2 size={10} /> : null}
          {STATUS_LABELS[val] || val}
        </span>
      ),
    },
  ]);

  const expenseTab = {
    id: 'BUDGET_EXPENSE',
    label: 'Expense Lines',
    icon: <Wallet size={18} />,
    data: expenseRowsData,
    loading,
    totals: {
      budget: totals.expBudget,
      actual: totals.expActual,
      variance: totals.expVariance,
    },
    columns: makeColumns('EXPENSE'),
    kpis,
    chartConfig: {
      title: `${periodLabel(period)} · Expense Budget vs Actual`,
      type: 'bar',
      data: expenseRowsData.map((r) => ({ name: r.category, Budget: r.budget, Actual: r.actual })),
      series: [
        { key: 'Budget', name: 'Budget', color: 'var(--color-accent-signature)' },
        { key: 'Actual', name: 'Actual', color: '#ef4444' },
      ],
    },
    detailFields: [
      { key: 'actual', label: 'Actual Spend', type: 'currency', isHero: true },
      { key: 'category', label: 'Category' },
      { key: 'budget', label: 'Budget', type: 'currency' },
      { key: 'variance', label: 'Variance', type: 'currency' },
      { key: 'variancePct', label: 'Variance %' },
      { key: 'status', label: 'Status' },
      { key: 'utilization', label: 'Budget Utilization %' },
    ],
  };

  const revenueTab = {
    id: 'BUDGET_REVENUE',
    label: 'Revenue Lines',
    icon: <TrendingUp size={18} />,
    data: revenueRowsData,
    loading,
    totals: {
      budget: totals.revBudget,
      actual: totals.revActual,
      variance: totals.revVariance,
    },
    columns: makeColumns('REVENUE'),
    kpis,
    chartConfig: {
      title: `${periodLabel(period)} · Revenue Budget vs Actual`,
      type: 'bar',
      data: revenueRowsData.map((r) => ({ name: r.category, Budget: r.budget, Actual: r.actual })),
      series: [
        { key: 'Budget', name: 'Budget', color: 'var(--color-accent-signature)' },
        { key: 'Actual', name: 'Actual', color: '#10b981' },
      ],
    },
    detailFields: [
      { key: 'actual', label: 'Actual Revenue', type: 'currency', isHero: true },
      { key: 'category', label: 'Category' },
      { key: 'budget', label: 'Budget', type: 'currency' },
      { key: 'variance', label: 'Variance', type: 'currency' },
      { key: 'variancePct', label: 'Variance %' },
      { key: 'status', label: 'Status' },
    ],
  };

  const stat = (label, value, cls = 'text-ink') => (
    <span className="ml-2.5 text-right">
      <small className="block font-tight text-[10.5px] font-semibold uppercase tracking-[0.06em] text-mute">{label}</small>
      <b className={`font-tight text-[14px] font-semibold tabular-nums ${cls}`}>{value}</b>
    </span>
  );
  return (
    <div>
      {/* Period + quick actions (reports-18) */}
      <div className="no-print mb-4 flex flex-wrap items-center gap-2.5 rounded-[14px] border border-line bg-tile px-3.5 py-2.5">
        <Eyebrow>Period</Eyebrow>
        <select
          value={period}
          onChange={(e) => setPeriod(e.target.value)}
          aria-label="Budget period"
          className="h-[34px] cursor-pointer rounded-pill bg-surface pl-3.5 pr-2 font-tight text-[13px] font-semibold text-ink-2 shadow-[inset_0_0_0_1px_var(--color-line)] outline-none focus-visible:shadow-[inset_0_0_0_2px_var(--color-amber)]"
        >
          {periods.map((p) => (
            <option key={p} value={p}>{periodLabel(p)}</option>
          ))}
        </select>
        <ReportButton tone="ghost" icon={Copy} onClick={handleCopyLastMonth}>Copy Last Month</ReportButton>
        <ReportButton tone="ghost" icon={Sparkles} onClick={handleSuggestAvg}>Suggest from 3-mo Avg</ReportButton>
        <div className="flex-1" />
        <Badge tone="good"><Cloud size={11} aria-hidden="true" /> Cloud-synced</Badge>
        {stat('Planned Profit', formatINR(totals.plannedProfit))}
        {stat('Actual Profit', formatINR(totals.actualProfit), totals.actualProfit >= 0 ? 'text-good-text' : 'text-bad-text')}
        {stat('On-Track', `${totals.onTrack}/${totals.totalLines || 0}`)}
      </div>

      <p className="no-print -mt-2 mb-3.5 flex items-center gap-1.5 text-[12.5px] text-body">
        <Edit3 size={12} className="text-amber-text" aria-hidden="true" />
        Tip: Click any Budget cell to edit. Changes sync across all devices in real-time.
      </p>

      <PremiumReportView error={loadError(rdErr1, rdErr2, rdErr3, rdErr4)} onRetry={() => { rdRe1(); rdRe2(); rdRe3(); refetchBudgets(); }} dateWindow={win} title="Budget vs Actual" tabs={[expenseTab, revenueTab]} />
    </div>
  );
};

export default BudgetVsActualReport;
