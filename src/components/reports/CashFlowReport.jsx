import React, { useMemo } from 'react';
import { isCountableSale } from './reportUtils';
import useReportData from './useReportData';
import { loadError } from '../../lib/reportsView';
import useDateWindow from './useDateWindow';
import PremiumReportView from './PremiumReportView';
import { shopDayOf, shopToday } from '../../lib/gstPeriod';
import {
  ArrowDownCircle, ArrowUpCircle, Wallet, Briefcase,
  Building2, Droplets, TrendingUp, Calendar
} from 'lucide-react';
import { formatINR, round2 } from '../../utils/financialCalculations';
import { isSalaryExpense } from './salaryLines';
import { supplierCashOut, addSupplierOutByMonth } from './supplierCashOut';

// Expenses booked without money moving: a staff advance recovered or written
// off, and stock written off. The server posts no cash-book row for them.
const NO_CASH_METHODS = ['ADVANCE', 'ADJUSTMENT'];
const movesCash = (e) => !NO_CASH_METHODS.includes(String(e.payment_method || '').toUpperCase());

/**
 * Cash Flow Statement (Indirect Method)
 * -------------------------------------
 * Groups cash movements into:
 *   1. Operating activities (customer receipts, vendor payments, payroll, expenses)
 *   2. Investing activities (vehicle purchases, fixed assets)
 *   3. Financing activities (owner contributions, loans — placeholder)
 */
const CashFlowReport = () => {
  // This calendar year (from 1 January) by default. These queries were previously
  // unfiltered and read the whole table on every load.
  const win = useDateWindow('YEAR');
  const { data: salesRaw, loading: l1, error: rdErr1, refetch: rdRe1 } = useReportData({ table: 'sales', select: 'totalAmount, paymentMethod, date, voided_at, status, paymentStatus', dateColumn: 'date', filters: win.filters });
  // Voided and cancelled sales are not revenue and were being counted here.
  const sales = useMemo(() => (salesRaw || []).filter(isCountableSale), [salesRaw]);
  const { data: expenseRows, loading: l2, error: rdErr2, refetch: rdRe2 } = useReportData({ table: 'expenses', select: 'amount, category, date, payroll_id, payment_method', dateColumn: 'date', filters: win.filters });
  // Only the ones that moved money: covers the salary line and the other one.
  const expenses = useMemo(() => (expenseRows || []).filter(movesCash), [expenseRows]);
  // Staff advances, from the cash book: OUT when given, IN when paid back.
  const { data: advanceTxns, loading: l8, error: rdErr8, refetch: rdRe8 } = useReportData({ table: 'account_transactions', select: 'id, date, direction, amount, ref_type', dateColumn: 'date', filters: win.filters, params: { ref_type: 'STAFF_ADVANCE' } });
  const { data: payroll, loading: l3, error: rdErr3, refetch: rdRe3 } = useReportData({ table: 'payroll', select: 'amount, processed_at', dateColumn: 'processed_at', filters: win.filters });
  // Money handed to suppliers, from the cash/bank ledger (supplierCashOut.js):
  // bills paid at the counter and later supplier payments, as posted.
  const { data: billOut, loading: l4, error: rdErr4, refetch: rdRe4 } = useReportData({ table: 'account_transactions', select: 'id, date, direction, amount, ref_type', dateColumn: 'date', filters: win.filters, params: { ref_type: 'PURCHASE', direction: 'OUT' } });
  const { data: payOut, loading: l6, error: rdErr6, refetch: rdRe6 } = useReportData({ table: 'account_transactions', select: 'id, date, direction, amount, ref_type', dateColumn: 'date', filters: win.filters, params: { ref_type: 'SUPPLIER_PAYMENT', direction: 'OUT' } });
  // Money paid back to customers (cash return and refund): the cash-book rows
  // the refund trigger posts, ref_type CLIENT_REFUND, direction OUT.
  const { data: refundOut, loading: l7, error: rdErr7, refetch: rdRe7 } = useReportData({ table: 'account_transactions', select: 'id, date, direction, amount, ref_type', dateColumn: 'date', filters: win.filters, params: { ref_type: 'CLIENT_REFUND', direction: 'OUT' } });
  const { data: vehicles, loading: l5, error: rdErr5, refetch: rdRe5 } = useReportData({ table: 'vehicles', select: '*' });

  const loading = l1 || l2 || l3 || l4 || l5 || l6 || l7 || l8;

  const cashFlow = useMemo(() => {
    // --- Operating inflows ---
    const cashSales = sales
      .filter((s) => {
        const m = (s.paymentMethod || 'CASH').toUpperCase();
        return m !== 'CREDIT';
      })
      .reduce((a, s) => a + (Number(s.totalAmount) || 0), 0);

    const creditSales = sales
      .filter((s) => {
        const m = (s.paymentMethod || 'CASH').toUpperCase();
        return m === 'CREDIT';
      })
      .reduce((a, s) => a + (Number(s.totalAmount) || 0), 0);

    // --- Operating outflows ---
    // Salaries sit in the expenses (a pay run writes them there): they are
    // taken out of operating expenses and shown as paid to employees.
    const sumOf = (rows) => rows.reduce((a, r) => a + (Number(r.amount) || 0), 0);
    const totalExpenses = sumOf(expenses.filter((e) => !isSalaryExpense(e)));
    const totalPayroll = sumOf(expenses.filter(isSalaryExpense)) + sumOf(payroll);

    const supplierTxns = [...(billOut || []), ...(payOut || [])];
    const paidPurchases = supplierCashOut(supplierTxns);
    const refundRows = (refundOut || []).filter((t) => String(t.ref_type || '').toUpperCase() === 'CLIENT_REFUND' && String(t.direction || '').toUpperCase() === 'OUT');
    const totalRefunds = refundRows.reduce((a, t) => a + (Number(t.amount) || 0), 0);

    const advanceRows = (advanceTxns || []).filter((t) => String(t.ref_type || '').toUpperCase() === 'STAFF_ADVANCE');
    const advanceIn = (t) => String(t.direction || '').toUpperCase() === 'IN';
    const advancesRepaid = sumOf(advanceRows.filter(advanceIn));
    const advancesGiven = sumOf(advanceRows.filter((t) => !advanceIn(t)));

    // --- Investing ---
    const vehiclePurchases = vehicles.reduce((a, v) => a + (Number(v.book_value ?? v.cost ?? 0)), 0);

    // --- Monthly breakdown ---
    const monthly = {};
    // Months are those of the shop's days, not of the browser's clock.
    const monthName = (ym) => new Date(`${ym}-01T00:00:00Z`)
      .toLocaleString('default', { month: 'short', year: '2-digit', timeZone: 'UTC' });
    const [year, month] = shopToday().split('-').map(Number);
    for (let i = 5; i >= 0; i--) {
      const key = monthName(new Date(Date.UTC(year, month - 1 - i, 1)).toISOString().slice(0, 7));
      monthly[key] = { name: key, Inflow: 0, Outflow: 0, Net: 0 };
    }
    const getKey = (date) => {
      const day = shopDayOf(date);
      return day ? monthName(day.slice(0, 7)) : null;
    };

    sales.forEach((s) => {
      const m = (s.paymentMethod || 'CASH').toUpperCase();
      if (m === 'CREDIT') return;
      const k = getKey(s.date);
      if (monthly[k]) monthly[k].Inflow += Number(s.totalAmount) || 0;
    });
    expenses.forEach((e) => {
      const k = getKey(e.date);
      if (monthly[k]) monthly[k].Outflow += Number(e.amount) || 0;
    });
    payroll.forEach((p) => {
      const k = getKey(p.processed_at);
      if (monthly[k]) monthly[k].Outflow += Number(p.amount) || 0;
    });
    // Supplier money out, the same rows as the statement line above.
    addSupplierOutByMonth(monthly, supplierTxns, getKey);
    refundRows.forEach((t) => {
      const k = getKey(t.date);
      if (monthly[k]) monthly[k].Outflow += Number(t.amount) || 0;
    });
    advanceRows.forEach((t) => {
      const k = getKey(t.date);
      if (monthly[k]) monthly[k][advanceIn(t) ? 'Inflow' : 'Outflow'] += Number(t.amount) || 0;
    });
    Object.values(monthly).forEach((m) => { m.Net = round2(m.Inflow - m.Outflow); });

    // --- Build the statement ---
    const operatingLines = [
      { section: 'OPERATING', label: 'Cash receipts from customers (cash sales)', amount: round2(cashSales), direction: 'IN' },
      { section: 'OPERATING', label: 'Cash receipts from credit customers (collections proxy)', amount: 0, direction: 'IN', note: 'Tracked via AR reductions' },
      { section: 'OPERATING', label: 'Cash paid to suppliers (paid purchases)', amount: round2(-paidPurchases), direction: 'OUT' },
      { section: 'OPERATING', label: 'Cash paid for operating expenses', amount: round2(-totalExpenses), direction: 'OUT' },
      { section: 'OPERATING', label: 'Cash paid to employees (payroll)', amount: round2(-totalPayroll), direction: 'OUT' },
      { section: 'OPERATING', label: 'Cash paid back to customers (refunds)', amount: round2(-totalRefunds), direction: 'OUT' },
      { section: 'OPERATING', label: 'Staff advances (given, less paid back)', amount: round2(advancesRepaid - advancesGiven), direction: advancesRepaid > advancesGiven ? 'IN' : 'OUT' },
    ];
    const operatingNet = operatingLines.reduce((a, l) => a + l.amount, 0);

    const investingLines = [
      { section: 'INVESTING', label: 'Investment in fixed assets (vehicles/fleet)', amount: round2(-vehiclePurchases), direction: 'OUT' },
    ];
    const investingNet = investingLines.reduce((a, l) => a + l.amount, 0);

    const financingLines = [
      { section: 'FINANCING', label: 'Owner contributions', amount: 0, direction: 'IN' },
      { section: 'FINANCING', label: 'Loan proceeds / repayments', amount: 0, direction: 'IN' },
    ];
    const financingNet = financingLines.reduce((a, l) => a + l.amount, 0);

    const netChange = round2(operatingNet + investingNet + financingNet);

    const rows = [
      ...operatingLines,
      { section: 'OPERATING', label: 'Net Cash from Operating Activities', amount: round2(operatingNet), isSubtotal: true },
      ...investingLines,
      { section: 'INVESTING', label: 'Net Cash from Investing Activities', amount: round2(investingNet), isSubtotal: true },
      ...financingLines,
      { section: 'FINANCING', label: 'Net Cash from Financing Activities', amount: round2(financingNet), isSubtotal: true },
      { section: 'SUMMARY', label: 'Net Change in Cash', amount: netChange, isSubtotal: true, isTotal: true },
    ];

    return {
      rows,
      operatingNet: round2(operatingNet),
      investingNet: round2(investingNet),
      financingNet: round2(financingNet),
      netChange,
      totalInflow: round2(cashSales + advancesRepaid),
      totalOutflow: round2(paidPurchases + totalExpenses + totalPayroll + vehiclePurchases + totalRefunds + advancesGiven),
      monthly: Object.values(monthly),
      creditSales: round2(creditSales),
    };
  }, [sales, expenses, payroll, billOut, payOut, refundOut, advanceTxns, vehicles]);

  const kpis = [
    {
      id: 'opening', label: 'Operating Cash Flow', value: cashFlow.operatingNet,
      trend: 0, trendDir: 'none',
      color: cashFlow.operatingNet >= 0 ? 'emerald' : 'rose',
      chartData: cashFlow.monthly.map((m) => ({ value: m.Net })),
    },
    {
      id: 'investing', label: 'Investing Cash Flow', value: cashFlow.investingNet,
      trend: 0, trendDir: 'none', color: 'amber',
      chartData: cashFlow.monthly.map((m) => ({ value: m.Outflow * 0.1 })),
    },
    {
      id: 'financing', label: 'Financing Cash Flow', value: cashFlow.financingNet,
      trend: 0, trendDir: 'none', color: 'indigo',
      chartData: [{ value: 0 }, { value: 0 }, { value: 0 }],
    },
    {
      id: 'net', label: 'Net Change in Cash', value: cashFlow.netChange,
      trend: Math.abs(cashFlow.netChange / (cashFlow.totalInflow || 1) * 100).toFixed(1),
      trendDir: cashFlow.netChange >= 0 ? 'up' : 'down',
      color: cashFlow.netChange >= 0 ? 'emerald' : 'rose',
      chartData: cashFlow.monthly.map((m) => ({ value: m.Net })),
    },
  ];

  const renderSectionBadge = (val) => {
    const colors = {
      OPERATING: 'bg-good-soft text-good-text',
      INVESTING: 'bg-accent-signature/10 text-amber-text',
      FINANCING: 'bg-accent-signature/10 text-amber-text',
      SUMMARY: 'bg-ink-primary text-white',
    };
    return (
      <span className={`inline-flex items-center gap-1.5 px-2 py-1 rounded-full text-[12px] font-semibold uppercase ${colors[val] || 'bg-muted text-ink-2'}`}>
        {val}
      </span>
    );
  };

  const cashTab = {
    id: 'CASH_FLOW_STATEMENT',
    label: 'Cash Flow Statement',
    icon: <Droplets size={18} />,
    data: cashFlow.rows,
    loading: loading,
    totals: { amount: cashFlow.netChange },
    columns: [
      { key: 'section', label: 'Activity', sortable: false, width: 140, render: renderSectionBadge },
      {
        key: 'label', label: 'Line Item', sortable: false, width: 420,
        render: (val, row) => (
          <span className={`${row.isSubtotal ? 'font-semibold text-ink uppercase tracking-tight' : 'font-semibold text-ink-2'} ${row.isTotal ? 'text-[13px]' : 'text-[12px]'}`}>
            {val}
          </span>
        ),
      },
      {
        key: 'amount', label: 'Amount', type: 'currency', align: 'right', sortable: false, width: 200,
        render: (val, row) => {
          const cls = val > 0 ? 'text-good-text' : val < 0 ? 'text-bad-text' : 'text-body';
          return (
            <span className={`${row.isSubtotal ? 'font-semibold' : 'font-semibold'} ${cls} ${row.isTotal ? 'text-[14px]' : ''}`}>
              {formatINR(val)}
            </span>
          );
        },
      },
      { key: 'direction', label: 'Flow', width: 100, render: (val, row) => {
        if (row.isSubtotal) return null;
        return val === 'IN'
          ? <ArrowDownCircle size={16} className="text-good-text" />
          : <ArrowUpCircle size={16} className="text-bad-text" />;
      }},
    ],
    kpis: kpis,
    chartConfig: {
      title: 'Monthly Cash Flow (Last 6 Months)',
      type: 'bar',
      data: cashFlow.monthly,
      series: [
        { key: 'Inflow', name: 'Inflow', color: '#10b981' },
        { key: 'Outflow', name: 'Outflow', color: '#ef4444' },
      ],
    },
    detailFields: [
      { key: 'amount', label: 'Amount', type: 'currency', isHero: true },
      { key: 'label', label: 'Description', icon: <Wallet size={12} /> },
      { key: 'section', label: 'Activity Type', icon: <Briefcase size={12} /> },
      { key: 'direction', label: 'Direction' },
      { key: 'note', label: 'Note' },
    ],
  };

  return <PremiumReportView error={loadError(rdErr1, rdErr2, rdErr3, rdErr4, rdErr5, rdErr6, rdErr7, rdErr8)} onRetry={() => { rdRe1(); rdRe2(); rdRe3(); rdRe4(); rdRe5(); rdRe6(); rdRe7(); rdRe8(); }} dateWindow={win} title="Cash Flow" tabs={[cashTab]} />;
};

export default CashFlowReport;
