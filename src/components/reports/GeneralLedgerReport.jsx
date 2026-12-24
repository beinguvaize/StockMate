import React, { useMemo } from 'react';
import useReportData from './useReportData';
import { loadError } from '../../lib/reportsView';
import useDateWindow from './useDateWindow';
import PremiumReportView from './PremiumReportView';
import { BookOpen, TrendingUp, TrendingDown, Calendar, Receipt, Tag, Landmark } from 'lucide-react';
import { formatINR, round2 } from '../../utils/financialCalculations';
import { formatDate } from '../../lib/utils';
import { payrollWithMoney } from './salaryLines';
import { purchaseGlLines } from '../../lib/glPurchaseLines';
import { supplierPaymentGlEntry, clientPaymentGlEntry, clientRefundGlEntry } from '../../lib/glPaymentLines';
import useGlPayments from './useGlPayments';
import useGlSales from './useGlSales';
import { saleGlEntry, saleReceiptGlEntry, inferredSaleReceiptGlEntry, salesReturnGlEntry } from '../../lib/glSaleLines';

/**
 * General Ledger Report
 * ---------------------
 * Synthesizes journal entries from operational tables (sales, expenses, payroll, purchases, payments).
 * Each business event creates paired debit/credit lines to preserve double-entry integrity.
 *
 * Posting rules (simplified):
 *   SALE          : DR Accounts Receivable  CR Sales Revenue (net of GST), CR Output GST
 *                   (gl_post_sale_row; every sale, cash or credit, walk-in or named)
 *   COGS          : DR COGS            CR Inventory   (same journal as the sale)
 *   SALE RECEIPT  : DR Cash            CR Accounts Receivable, one per cash-ledger
 *                   SALE row (gl_post_sale_receipt_row); a refund row reverses it
 *   SALE RETURN   : DR Sales Revenue, DR Output GST  CR Receivables (client) or Cash
 *                   DR Inventory  CR COGS for the returned cost (gl_post_sales_returns)
 *   EXPENSE       : DR Operating Expense     CR Cash
 *   PAYROLL       : DR Payroll Expense       CR Cash
 *   PURCHASE      : DR Inventory       CR Accounts Payable (or Cash)
 *   SUPPLIER PAY  : DR Accounts Payable      CR Cash   (gl_post_supplier_payment_row)
 *   CLIENT PAY    : DR Cash            CR Accounts Receivable (gl_post_client_payment_row)
 */
const GeneralLedgerReport = () => {
  // This calendar year (from 1 January) by default. These queries were previously
  // unfiltered and read the whole table on every load.
  const win = useDateWindow('YEAR');
  // Sales, cash-ledger sale receipts and sales returns, read to the end
  // (useGlSales): a failed or cut-short read shows its error.
  const {
    sales: glSales, receipts: saleReceipts, returns: salesReturns, ledgerSaleIds, taxMode,
    loading: l1, error: rdErr1, refetch: rdRe1,
  } = useGlSales(win.filters?.dateRange);
  const { data: expenses, loading: l2, error: rdErr2, refetch: rdRe2 } = useReportData({ table: 'expenses', select: '*', dateColumn: 'date', filters: win.filters });
  const { data: payroll, loading: l3, error: rdErr3, refetch: rdRe3 } = useReportData({ table: 'payroll', select: '*', dateColumn: 'processed_at', filters: win.filters });
  const { data: purchases, loading: l4, error: rdErr4, refetch: rdRe4 } = useReportData({ table: 'purchases', select: 'id, date, total_amount, paid_amount, supplier_name, payment_type, itc_eligible, prices_include_gst, cgst_amount, sgst_amount, igst_amount', dateColumn: 'date', filters: win.filters });

  // Money paid to suppliers and received from clients, as the server's GL
  // posts it (lib/glPaymentLines). Without these Payables only ever grew and
  // Receivables never came down. A failed read shows its error, never a
  // ledger quietly missing payments.
  const { supplierPayments, clientPayments, clientRefunds = [], loading: l5, error: rdErr5, refetch: rdRe5 } = useGlPayments(win.filters?.dateRange);

  const loading = l1 || l2 || l3 || l4 || l5;

  // Convert operational events to ledger entries
  const ledgerEntries = useMemo(() => {
    const entries = [];
    let seq = 0;
    const addEntry = (e) => entries.push({ ...e, id: `GL-${String(++seq).padStart(6, '0')}` });

    // Sales, their receipts and sales returns, as the server posts them
    // (lib/glSaleLines): the sale always Dr Receivables / Cr Sales net of GST
    // and Output GST; the money clears Receivables from the cash ledger. A
    // voided, cancelled or zero sale posts nothing, its COGS included.
    const postLines = (entry, ref, type, lines) => lines.forEach((ln) => addEntry({
      date: entry.date, reference: ref, type, ...ln,
    }));
    glSales.forEach((s) => {
      const refId = String(s.id || '').slice(0, 8).toUpperCase();
      const entry = saleGlEntry(s, s.sale_items, taxMode);
      if (entry) {
        postLines(entry, `SALE-${refId}`, 'SALE', entry.lines);
        postLines(entry, `COGS-${refId}`, 'COGS', entry.cogsLines);
      }
      // A sale rung before the cash ledger recorded sales: the server's
      // inferred receipt (no ledger row for it on any date).
      const inferred = inferredSaleReceiptGlEntry(s, ledgerSaleIds.has(String(s.id)));
      if (inferred) postLines(inferred, `RCPT-${refId}`, 'SALE_RECEIPT', inferred.lines);
    });
    saleReceipts.forEach((a) => {
      const entry = saleReceiptGlEntry(a);
      if (!entry) return;
      postLines(entry, `SRCPT-${String(a.id || '').slice(-12).toUpperCase()}`, 'SALE_RECEIPT', entry.lines);
    });
    salesReturns.forEach((r) => {
      const entry = salesReturnGlEntry(r, r.sales_return_items, taxMode);
      if (!entry) return;
      const refId = String(r.id || '').slice(0, 12).toUpperCase();
      postLines(entry, `RET-${refId}`, 'SALE_RETURN', entry.lines);
      postLines(entry, `RET-${refId}`, 'COGS', entry.cogsLines);
    });

    // Expenses
    expenses.forEach((e) => {
      const refId = (e.id || '').slice(0, 8).toUpperCase();
      const amount = Number(e.amount) || 0;
      addEntry({
        date: e.date,
        reference: `EXP-${refId}`,
        description: e.category || e.description || 'Operating Expense',
        account: 'Operating Expenses',
        accountCode: '5200',
        debit: amount,
        credit: 0,
        type: 'EXPENSE',
      });
      addEntry({
        date: e.date,
        reference: `EXP-${refId}`,
        description: e.category || 'Operating Expense',
        account: 'Cash & Bank',
        accountCode: '1000',
        debit: 0,
        credit: amount,
        type: 'EXPENSE',
      });
    });

    // Payroll
    payrollWithMoney(payroll).forEach((p) => {
      const refId = (p.id || '').slice(0, 8).toUpperCase();
      const amount = Number(p.amount) || 0;
      const date = p.processed_at || p.date;
      addEntry({
        date,
        reference: `PAY-${refId}`,
        description: 'Payroll disbursement',
        account: 'Payroll Expense',
        accountCode: '5100',
        debit: amount,
        credit: 0,
        type: 'PAYROLL',
      });
      addEntry({
        date,
        reference: `PAY-${refId}`,
        description: 'Payroll disbursement',
        account: 'Cash & Bank',
        accountCode: '1000',
        debit: 0,
        credit: amount,
        type: 'PAYROLL',
      });
    });

    // Purchases
    purchases.forEach((p) => {
      const refId = (p.id || '').slice(0, 8).toUpperCase();
      // Paid now -> Cr Cash & Bank, credit -> Cr Payables, decided from
      // payment_type as gl_post_purchase_row does (lib/glPurchaseLines).
      purchaseGlLines(p).forEach((line) => addEntry({
        date: p.date,
        reference: `PUR-${refId}`,
        type: 'PURCHASE',
        ...line,
      }));
    });

    // Supplier payments: Dr Payables / Cr Cash, one journal per live row.
    supplierPayments.forEach((sp) => {
      const entry = supplierPaymentGlEntry(sp);
      if (!entry) return;
      entry.lines.forEach((line) => addEntry({
        date: entry.date,
        reference: `SPAY-${sp.id}`,
        type: 'SUPPLIER_PAYMENT',
        ...line,
      }));
    });

    // Client payments: Dr Cash / Cr Receivables, one journal per live row.
    clientPayments.forEach((cp) => {
      const entry = clientPaymentGlEntry(cp);
      if (!entry) return;
      const refId = String(cp.id || '').slice(0, 8).toUpperCase();
      entry.lines.forEach((line) => addEntry({
        date: entry.date,
        reference: `RCPT-${refId}`,
        type: 'CLIENT_PAYMENT',
        ...line,
      }));
    });

    // Refunds to named clients: Dr Receivables / Cr Cash, one journal per
    // live row (walk-in refunds post none).
    clientRefunds.forEach((rf) => {
      const entry = clientRefundGlEntry(rf);
      if (!entry) return;
      const refId = String(rf.id || '').slice(-8).toUpperCase();
      entry.lines.forEach((line) => addEntry({
        date: entry.date,
        reference: `RFD-${refId}`,
        type: 'CLIENT_REFUND',
        ...line,
      }));
    });

    // Sort newest first
    return entries.sort((a, b) => (b.date > a.date ? 1 : b.date < a.date ? -1 : 0));
  }, [glSales, saleReceipts, salesReturns, ledgerSaleIds, taxMode, expenses, payroll, purchases, supplierPayments, clientPayments, clientRefunds]);

  // Account summary
  const accountSummary = useMemo(() => {
    const byAccount = {};
    ledgerEntries.forEach((e) => {
      const key = e.accountCode;
      if (!byAccount[key]) {
        byAccount[key] = { accountCode: e.accountCode, account: e.account, debit: 0, credit: 0, balance: 0, entries: 0 };
      }
      byAccount[key].debit += e.debit;
      byAccount[key].credit += e.credit;
      byAccount[key].balance = byAccount[key].debit - byAccount[key].credit;
      byAccount[key].entries += 1;
    });
    return Object.values(byAccount)
      .map((a) => ({ ...a, debit: round2(a.debit), credit: round2(a.credit), balance: round2(a.balance) }))
      .sort((a, b) => a.accountCode.localeCompare(b.accountCode));
  }, [ledgerEntries]);

  const totals = useMemo(() => {
    const debit = ledgerEntries.reduce((a, e) => a + e.debit, 0);
    const credit = ledgerEntries.reduce((a, e) => a + e.credit, 0);
    return { debit: round2(debit), credit: round2(credit), count: ledgerEntries.length };
  }, [ledgerEntries]);

  const kpis = [
    { id: 'entries', label: 'Ledger Entries', value: totals.count, trend: 0, trendDir: 'none', color: 'indigo', chartData: [] },
    { id: 'dr', label: 'Total Debits', value: totals.debit, trend: 0, trendDir: 'up', color: 'emerald', chartData: [] },
    { id: 'cr', label: 'Total Credits', value: totals.credit, trend: 0, trendDir: 'up', color: 'rose', chartData: [] },
    { id: 'accts', label: 'Active Accounts', value: accountSummary.length, trend: 0, trendDir: 'none', color: 'amber', chartData: [] },
  ];

  const renderTypeBadge = (val) => {
    const colors = {
      SALE: 'bg-good-soft text-good-text',
      SALE_RECEIPT: 'bg-good-soft text-good-text',
      SALE_RETURN: 'bg-bad-soft text-bad-text',
      COGS: 'bg-accent-signature/10 text-amber-text',
      EXPENSE: 'bg-bad-soft text-bad-text',
      PAYROLL: 'bg-accent-signature/10 text-amber-text',
      PURCHASE: 'bg-info-soft text-info-text',
      SUPPLIER_PAYMENT: 'bg-info-soft text-info-text',
      CLIENT_PAYMENT: 'bg-good-soft text-good-text',
      CLIENT_REFUND: 'bg-out-soft text-out',
    };
    return (
      <span className={`inline-flex items-center gap-1.5 px-2 py-1 rounded-full text-[12px] font-semibold uppercase ${colors[val] || 'bg-muted text-ink-2'}`}>
        {val === 'CLIENT_REFUND' ? 'Refund' : String(val || '').replace(/_/g, ' ')}
      </span>
    );
  };

  const journalTab = {
    id: 'GL_JOURNAL',
    label: 'Journal Entries',
    icon: <BookOpen size={18} />,
    data: ledgerEntries,
    loading: loading,
    totals: { debit: totals.debit, credit: totals.credit },
    columns: [
      { key: 'date', label: 'Date', type: 'date', sortable: true, width: 120 },
      { key: 'id', label: 'Entry #', sortable: true, width: 130, render: (val) => <span className="tabular-nums text-[11.5px] bg-tile px-2 py-0.5 rounded border border-border/60 font-semibold">{val}</span> },
      { key: 'reference', label: 'Reference', sortable: true, width: 150, render: (val) => <span className="tabular-nums text-[11.5px] font-semibold text-body">{val}</span> },
      { key: 'type', label: 'Type', width: 110, render: renderTypeBadge },
      { key: 'accountCode', label: 'GL', width: 80, render: (val) => <span className="tabular-nums text-[11.5px] bg-tile px-2 py-0.5 rounded border border-border/60 font-semibold">{val}</span> },
      { key: 'account', label: 'Account', sortable: true, width: 200, render: (val) => <span className="font-semibold text-ink uppercase tracking-tight">{val}</span> },
      { key: 'description', label: 'Description', width: 220, render: (val) => <span className="text-[12px] text-ink-2">{val}</span> },
      { key: 'debit', label: 'Debit', type: 'currency', align: 'right', sortable: true, width: 150, render: (val) => val > 0 ? <span className="font-semibold text-amber-text">{formatINR(val)}</span> : <span className="text-body">—</span> },
      { key: 'credit', label: 'Credit', type: 'currency', align: 'right', sortable: true, width: 150, render: (val) => val > 0 ? <span className="font-semibold text-good-text">{formatINR(val)}</span> : <span className="text-body">—</span> },
    ],
    kpis: kpis,
    chartConfig: {
      title: 'Daily Activity',
      type: 'area',
      data: (() => {
        const byDay = {};
        ledgerEntries.forEach((e) => {
          const day = (e.date || '').slice(0, 10);
          if (!byDay[day]) byDay[day] = { name: day, Debits: 0, Credits: 0 };
          byDay[day].Debits += e.debit;
          byDay[day].Credits += e.credit;
        });
        return Object.values(byDay).sort((a, b) => a.name.localeCompare(b.name));
      })(),
      series: [
        { key: 'Debits', name: 'Debits', color: 'var(--color-accent-signature)' },
        { key: 'Credits', name: 'Credits', color: '#10b981' },
      ],
    },
    detailFields: [
      { key: 'debit', label: 'Debit', type: 'currency', isHero: true },
      { key: 'credit', label: 'Credit', type: 'currency' },
      { key: 'date', label: 'Posted', type: 'date', icon: <Calendar size={12} /> },
      { key: 'reference', label: 'Reference', icon: <Receipt size={12} /> },
      { key: 'account', label: 'Account', icon: <Landmark size={12} /> },
      { key: 'accountCode', label: 'GL Code' },
      { key: 'description', label: 'Description' },
      { key: 'type', label: 'Transaction Type', icon: <Tag size={12} /> },
    ],
    filterConfig: [
      {
        key: 'type', label: 'Entry Type',
        options: [
          { value: 'SALE', label: 'Sale' },
          { value: 'SALE_RECEIPT', label: 'Sale receipt' },
          { value: 'SALE_RETURN', label: 'Sales return' },
          { value: 'COGS', label: 'COGS' },
          { value: 'EXPENSE', label: 'Expense' },
          ...(ledgerEntries.some((e) => e.type === 'PAYROLL') ? [{ value: 'PAYROLL', label: 'Payroll' }] : []),
          { value: 'PURCHASE', label: 'Purchase' },
          { value: 'SUPPLIER_PAYMENT', label: 'Supplier payment' },
          { value: 'CLIENT_PAYMENT', label: 'Client payment' },
          { value: 'CLIENT_REFUND', label: 'Refund to client' },
        ],
      },
    ],
  };

  const accountTab = {
    id: 'GL_ACCOUNTS',
    label: 'Account Summary',
    icon: <Landmark size={18} />,
    data: accountSummary,
    loading: loading,
    totals: {
      debit: totals.debit,
      credit: totals.credit,
      balance: round2(totals.debit - totals.credit),
    },
    columns: [
      { key: 'accountCode', label: 'Code', sortable: true, width: 100, render: (val) => <span className="tabular-nums text-[11.5px] bg-tile px-2 py-0.5 rounded border border-border/60 font-semibold">{val}</span> },
      { key: 'account', label: 'Account Name', sortable: true, width: 280, render: (val) => <span className="font-semibold text-ink uppercase tracking-tight">{val}</span> },
      { key: 'entries', label: 'Entries', align: 'right', sortable: true, width: 110, render: (val) => <span className="tabular-nums font-semibold text-body">{val}</span> },
      { key: 'debit', label: 'Total Debits', type: 'currency', align: 'right', sortable: true, width: 160, render: (val) => <span className="font-semibold text-amber-text">{formatINR(val)}</span> },
      { key: 'credit', label: 'Total Credits', type: 'currency', align: 'right', sortable: true, width: 160, render: (val) => <span className="font-semibold text-good-text">{formatINR(val)}</span> },
      { key: 'balance', label: 'Net Balance', type: 'currency', align: 'right', sortable: true, width: 160, render: (val) => (
        <span className={`font-semibold ${val >= 0 ? 'text-ink' : 'text-bad-text'}`}>{formatINR(val)}</span>
      )},
    ],
    kpis: kpis,
    chartConfig: {
      title: 'Net Balance by Account',
      type: 'bar',
      data: accountSummary.map((a) => ({ name: `${a.accountCode}`, value: a.balance })),
      series: [{ key: 'value', name: 'Balance', color: 'var(--color-accent-signature)' }],
    },
    detailFields: [
      { key: 'balance', label: 'Net Balance', type: 'currency', isHero: true },
      { key: 'accountCode', label: 'GL Code', icon: <Receipt size={12} /> },
      { key: 'account', label: 'Account', icon: <Landmark size={12} /> },
      { key: 'debit', label: 'Total Debits', type: 'currency' },
      { key: 'credit', label: 'Total Credits', type: 'currency' },
      { key: 'entries', label: 'Number of Entries' },
    ],
  };

  return <PremiumReportView error={loadError(rdErr1, rdErr2, rdErr3, rdErr4, rdErr5)} onRetry={() => { rdRe1(); rdRe2(); rdRe3(); rdRe4(); rdRe5(); }} dateWindow={win} title="General Ledger" tabs={[journalTab, accountTab]} />;
};

export default GeneralLedgerReport;
