import React, { useMemo } from 'react';
import useReportData from './useReportData';
import { loadError } from '../../lib/reportsView';
import useDateWindow from './useDateWindow';
import { gstFetchWindow, inShopPeriod, shopDayOf } from '../../lib/gstPeriod';
import { describePeriod } from '../../lib/payrollPeriods';
import { payLines, runTotal } from './payRunRows';
import PremiumReportView from './PremiumReportView';
import { 
  User, Briefcase, DollarSign, Calendar, Info, 
  Tag, Hash, Users, Banknote, LayoutGrid
} from 'lucide-react';

const HRReport = () => {
  // This calendar year (from 1 January) by default. The dated queries below passed
  // dateColumn without filters, so they read the whole table each load.
  const win = useDateWindow('YEAR');
  // 1. Fetch Employees & Payroll Data
  const { data: employees, loading: employeesLoading, error: rdErr1, refetch: rdRe1 } = useReportData({
    table: 'employees',
    select: '*',
    // Dimension table: never date-windowed. Filtering by created_at would
    // drop everyone hired before the window from the roster.
  });

  // processed_at is text with a time, so "up to the end date" as asked of the
  // server drops the last day: ask a day wider and keep the shop's own days.
  const { start, end } = win.range;
  const { data: askedRuns, loading: payrollLoading, error: rdErr2, refetch: rdRe2 } = useReportData({
    table: 'payroll',
    select: '*',
    dateColumn: 'processed_at', filters: { dateRange: gstFetchWindow(start, end) }
  });
  const runs = useMemo(() => askedRuns.filter((r) => inShopPeriod(r.processed_at, start, end)), [askedRuns, start, end]);
  const payroll = useMemo(() => payLines(runs).map((l) => ({ ...l, processed_at: shopDayOf(l.processed_at) })), [runs]);

  const loading = employeesLoading || payrollLoading;

  // 2. Process HR Metrics (Workforce Partition)
  const workforceMetrics = useMemo(() => {
    if (!employees.length) return { totalSalary: 0, headCount: 0, deptStats: [], kpis: [] };

    const totalSalary = employees.reduce((acc, e) => acc + (e.salary || 0), 0);
    const headCount = employees.length;

    const deptMap = employees.reduce((acc, e) => {
      const dept = e.department || 'Operations';
      if (!acc[dept]) acc[dept] = { name: dept, count: 0, cost: 0 };
      acc[dept].count += 1;
      acc[dept].cost += e.salary || 0;
      return acc;
    }, {});

    const deptStats = Object.values(deptMap).sort((a, b) => b.cost - a.cost);

    const kpis = [
      { id: 'hc', label: 'Active Personnel', value: headCount, trend: 0, trendDir: 'none', color: 'indigo', chartData: deptStats.map(d => ({ value: d.count })) },
      { id: 'load', label: 'Monthly Payroll', value: totalSalary, trend: 0, trendDir: 'none', color: 'emerald', chartData: deptStats.map(d => ({ value: d.cost })) }
    ];

    return { totalSalary, headCount, deptStats, kpis };
  }, [employees]);

  // 3. Process Payroll Metrics (Audit)
  const payrollMetrics = useMemo(() => {
    const totalDisbursed = runs.reduce((acc, r) => acc + runTotal(r), 0);
    const uniquePersonnel = [...new Set(payroll.map(p => p.employeeId))].length;

    const kpis = [
      { id: 'disb', label: 'Disbursed Value', value: totalDisbursed, trend: 0.5, trendDir: 'up', color: 'amber', chartData: [{ value: 10 }, { value: 12 }, { value: 11 }, { value: totalDisbursed }] },
      { id: 'staff', label: 'Authorized Node', value: uniquePersonnel, trend: 0, trendDir: 'none', color: 'indigo', chartData: [] }
    ];

    return { totalDisbursed, uniquePersonnel, kpis };
  }, [payroll, runs]);

  // 4. Tab Definitions
  const workforceTab = {
    id: 'WORKFORCE_LEDGER',
    label: 'Workforce Registry',
    icon: <Users size={18} />,
    data: employees,
    loading: loading,
    totals: { salary: workforceMetrics.totalSalary },
    columns: [
      { key: 'name', label: 'Personnel Entity', sortable: true, width: 220, render: (val, row) => (
        <div className="flex items-center gap-3">
          <div className="w-8 h-8 rounded-full bg-accent-signature/10 flex items-center justify-center text-amber-text font-semibold text-[11.5px] uppercase">{val.slice(0, 1)}</div>
          <span className="font-semibold text-ink uppercase tracking-tight">{val}</span>
        </div>
      )},
      { key: 'department', label: 'Operational Node', sortable: true, width: 150, render: (val) => <span className="text-[11.5px] font-semibold uppercase text-body tracking-[0.07em]">{val || 'OPERATIONS'}</span> },
      { key: 'salary', label: 'Monthly Delta (Salary)', type: 'currency', align: 'right', sortable: true, width: 180 },
      { key: 'status', label: 'Integrity', width: 120, render: (val) => (
        <div className="flex items-center gap-2 px-3 py-1 bg-good-soft text-good-text rounded-full text-[12px] font-semibold uppercase w-fit border border-good-soft">
          <div className="w-1 h-1 rounded-full bg-emerald-600" /> ACTIVE
        </div>
      )}
    ],
    kpis: workforceMetrics.kpis,
    chartConfig: { 
      title: "Cost distribution by department", type: 'pie', data: workforceMetrics.deptStats.map(d => ({ name: d.name, value: d.cost })),
      series: [{ key: 'value', name: 'Authorized Salary', color: 'var(--color-accent-signature)' }] 
    }
  };

  const auditTab = {
    id: 'PAYROLL_AUDIT',
    label: 'Disbursement Audit',
    icon: <Banknote size={18} />,
    data: payroll,
    loading: loading,
    totals: { amount: payrollMetrics.totalDisbursed },
    columns: [
      { key: 'processed_at', label: 'Sync Date', type: 'date', sortable: true, width: 150 },
      { key: 'employeeName', label: 'Personnel Reference', width: 200, render: (val, row) => <span className="tabular-nums text-[11.5px] bg-tile px-2 py-0.5 rounded border border-border/60 uppercase font-semibold">{val || String(row.employeeId || '').slice(0, 10)}</span> },
      { key: 'period', label: 'Fiscal Period', width: 160, render: (val) => <span className="text-[11.5px] font-semibold uppercase text-body tracking-[0.07em]">{describePeriod(val) || '—'}</span> },
      { key: 'amount', label: 'Magnitude', type: 'currency', align: 'right', sortable: true, width: 160 },
      { key: 'processed_by', label: 'Validator', width: 140, render: (val) => <span className="text-[11.5px] font-semibold text-body tabular-nums uppercase">{val || 'SYSTEM'}</span> }
    ],
    kpis: payrollMetrics.kpis,
    chartConfig: { 
      title: "Historical Expenditure Curve", type: 'line', data: [...runs].sort((a, b) => String(a.processed_at).localeCompare(String(b.processed_at))).slice(-10).map(r => ({ name: shopDayOf(r.processed_at), value: runTotal(r) })),
      series: [{ key: 'value', name: 'Amount Disbursed', color: '#10b981' }] 
    }
  };

  return <PremiumReportView error={loadError(rdErr1, rdErr2)} onRetry={() => { rdRe1(); rdRe2(); }} dateWindow={win} title="HR & Payroll" tabs={[workforceTab, auditTab]} />;
};

export default HRReport;
