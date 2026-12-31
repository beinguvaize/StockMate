/**
 * BillWiseProfitReport — one row per sale: revenue, cost, profit, margin.
 * Item revenue = qty * rate (fallback sellingPrice). Item cost = qty * costPrice.
 */
import React, { useState, useMemo } from 'react';
import useReportData from './useReportData';
import { loadError } from '../../lib/reportsView';
import { StatStrip } from './ReportBits';
import ReportHeader from './ReportHeader';
import ReportFilterRow from './ReportFilterRow';
import PLTieOut from './PLTieOut';
import { isCountableSale, presetRange } from './reportUtils';
import { formatCurrency } from '../../lib/utils';
import DataTable, { inr, pct, signedColour } from '../ui/DataTable';
import { billCostAfterReturns, returnsBySale } from '../../lib/billCost';
import { asText, quotedCell } from '../../lib/csvText';

function calcItemRevenue(item) {
  const qty  = Number(item.quantity || 0);
  const rate = Number(item.rate || item.sellingPrice || 0);
  return qty * rate;
}

function calcItemCost(item, costById) {
  const qty = Number(item.quantity || 0);
  // Sale items rarely store costPrice — resolve from the products table.
  const unit = Number(item.costPrice) ||
    costById[item.id] || costById[item.productId] || 0;
  return qty * unit;
}

const BillWiseProfitReport = () => {
  const [preset, setPreset]       = useState('TODAY');
  const [range,  setRange]        = useState(() => presetRange('TODAY'));
  const [customStart, setCustomStart] = useState('');
  const [customEnd,   setCustomEnd]   = useState('');
  const [showCustom,  setShowCustom]  = useState(false);
  const [q,           setQ]           = useState('');
  const [customer,    setCustomer]    = useState('ALL');
  const [outcome,     setOutcome]     = useState('ALL');

  const filters = useMemo(() => ({ dateRange: range }), [range]);

  const { data: salesRaw, loading, error: rdErr1, refetch: rdRe1 } = useReportData({
    table: 'sales', select: 'id, date, totalAmount, totalCogs, customerInfo, shopId, items, status, paymentStatus, voided_at',
    dateColumn: 'date', filters,
  });
  // Voided / cancelled sales owe nothing — keep them out of profit rows.
  const sales = useMemo(() => salesRaw.filter(isCountableSale), [salesRaw]);
  const { data: products, error: rdErr2, refetch: rdRe2 } = useReportData({ table: 'products', select: 'id, costPrice' });
  // FIFO actual costs from batch consumption (where available). Per-sale
  // COGS uses these first, falls back to products.costPrice otherwise.
  const { data: consumption, error: rdErr3, refetch: rdRe3 } = useReportData({
    table: 'sale_batch_consumption', select: 'sale_id, qty_taken, unit_cost',
  });
  // Returns credit the customer AND give the sale's cost back. Revenue is
  // netted by the amount credited; cost by the cost each return carries on its
  // lines, unless the return already lowered sales.totalCogs (cost_reversed > 0,
  // the rule before 20270117). Same figures as get_pl_ranged -- lib/billCost.
  const { data: returns, error: rdErr4, refetch: rdRe4 } = useReportData({
    table: 'sales_returns',
    select: 'sale_id, total_amount, cost_reversed, sales_return_items(quantity, cost_price, deleted_at)',
  });

  const applyPreset = (id) => {
    setPreset(id);
    if (id !== 'CUSTOM') { setRange(presetRange(id)); setShowCustom(false); }
    else setShowCustom(true);
  };

  const applyCustom = () => {
    if (customStart && customEnd) { setRange({ start: customStart, end: customEnd }); setShowCustom(false); }
  };

  const { allRows } = useMemo(() => {
    const costById = {};
    products.forEach(p => { costById[p.id] = Number(p.costPrice || 0); });
    // sale_id → actual FIFO COGS from batch consumption rows.
    const fifoBySale = {};
    (consumption || []).forEach(c => {
      const v = Number(c.qty_taken || 0) * Number(c.unit_cost || 0);
      fifoBySale[c.sale_id] = (fifoBySale[c.sale_id] || 0) + v;
    });
    // sale_id → that bill's returns (a credit note with no originating sale
    // belongs to no bill).
    const bySale = returnsBySale(returns);

    const rows = sales.map(s => {
      const items   = Array.isArray(s.items) ? s.items : [];
      // totalAmount is the post-discount amount actually billed — summing
      // qty×rate overstated revenue (and profit) by every bill discount.
      const billed  = Number(s.totalAmount)
        || items.reduce((acc, it) => acc + calcItemRevenue(it), 0);
      const saleReturns = bySale[s.id] || [];
      const returned = saleReturns.reduce((acc, r) => acc + Number(r.total_amount || 0), 0);
      const revenue = billed - returned;   // what the customer actually kept
      // sales.totalCogs is the source of truth (process_sale computes it,
      // including the cost-price fallback for unbatched stock), less what the
      // bill's returns gave back. The batch rows alone undercount when only
      // part of a sale had batch coverage, so they are only the fallback for
      // a bill with no stored cost.
      const cost = billCostAfterReturns(s.totalCogs, saleReturns, () => (
        fifoBySale[s.id] != null
          ? fifoBySale[s.id]
          : items.reduce((acc, it) => acc + calcItemCost(it, costById), 0)));
      const profit  = revenue - cost;
      const margin  = revenue > 0 ? (profit / revenue) * 100 : 0;
      const customer = s.customerInfo?.name || 'Walk-in';
      const ref      = (s.id || '').toUpperCase(); // id already SAL-prefixed — no double wrap / truncation
      return { date: s.date || '', ref, customer, revenue, cost, profit, margin, returned };
    }).sort((a, b) => b.date.localeCompare(a.date));

    return { allRows: rows };
  }, [sales, products, consumption, returns]);

  const rows = useMemo(() => {
    const needle = q.trim().toLowerCase();
    return allRows.filter(r => {
      if (customer !== 'ALL' && r.customer !== customer) return false;
      if (outcome === 'LOSS'   && r.profit >= 0) return false;
      if (outcome === 'PROFIT' && r.profit < 0)  return false;
      if (!needle) return true;
      return r.ref.toLowerCase().includes(needle) || r.customer.toLowerCase().includes(needle);
    });
  }, [allRows, q, customer, outcome]);

  // Totals reflect the filtered set: filtering to loss-making bills should
  // total those bills, not the whole period.
  const totals = useMemo(() => {
    const totalRevenue = rows.reduce((s, r) => s + r.revenue, 0);
    const totalCost    = rows.reduce((s, r) => s + r.cost, 0);
    const totalProfit  = totalRevenue - totalCost;
    return { totalRevenue, totalCost, totalProfit,
             blendedMargin: totalRevenue > 0 ? (totalProfit / totalRevenue) * 100 : 0 };
  }, [rows]);

  const customerOptions = useMemo(() => {
    const m = new Map();
    allRows.forEach(r => m.set(r.customer, (m.get(r.customer) || 0) + 1));
    return [...m.entries()].sort((a, b) => b[1] - a[1])
      .map(([value, n]) => ({ value, label: `${value} (${n})` }));
  }, [allRows]);

  const lossCount = useMemo(() => allRows.filter(r => r.profit < 0).length, [allRows]);
  const clearFilters = () => { setQ(''); setCustomer('ALL'); setOutcome('ALL'); };

  const exportCSV = () => {
    const r = [
      ['Date','Reference','Customer','Revenue','Cost','Profit','Margin %'],
      ...rows.map(r => [r.date, asText(r.ref), asText(r.customer), r.revenue.toFixed(2), r.cost.toFixed(2), r.profit.toFixed(2), r.margin.toFixed(1)+'%']),
    ];
    const csv  = r.map(row => row.map(quotedCell).join(',')).join('\n');
    const blob = new Blob([csv], { type: 'text/csv' });
    const url  = URL.createObjectURL(blob);
    const a    = document.createElement('a'); a.href = url;
    a.download = `billwise_profit_${range.start}_${range.end}.csv`;
    a.click(); URL.revokeObjectURL(url);
  };

  return (
    <div className="space-y-4 pb-16">
      <ReportHeader error={loadError(rdErr1, rdErr2, rdErr3, rdErr4)} onRetry={() => { rdRe1(); rdRe2(); rdRe3(); rdRe4(); }}
        title="Bill-wise Profit"
        subtitle={`${range.start === range.end ? range.start : `${range.start} → ${range.end}`}${loading ? '' : ` · ${rows.length} bill${rows.length === 1 ? '' : 's'}`}`}
        preset={preset}
        onPreset={applyPreset}
        showCustom={showCustom}
        customStart={customStart}
        customEnd={customEnd}
        setCustomStart={setCustomStart}
        setCustomEnd={setCustomEnd}
        onApplyCustom={applyCustom}
        onExport={exportCSV}
        exportLabel="Export CSV"
      />

      <ReportFilterRow
        search={q}
        onSearch={setQ}
        searchPlaceholder="Bill number or customer"
        selects={[
          { key: 'customer', label: 'All customers', value: customer, onChange: setCustomer, options: customerOptions },
          { key: 'outcome',  label: 'All bills',     value: outcome,  onChange: setOutcome,
            options: [
              { value: 'LOSS',   label: `Sold at a loss${lossCount ? ` (${lossCount})` : ''}` },
              { value: 'PROFIT', label: 'Profitable' },
            ] },
        ]}
        resultCount={rows.length}
        totalCount={allRows.length}
        onClear={clearFilters}
      />

      <StatStrip loading={loading} items={[
        { label: 'Revenue',       value: formatCurrency(totals.totalRevenue) },
        { label: 'Cost of goods', value: formatCurrency(totals.totalCost) },
        { label: 'Gross profit',  value: formatCurrency(totals.totalProfit), tone: totals.totalProfit >= 0 ? 'pos' : 'neg' },
        { label: 'Margin',        value: `${totals.blendedMargin.toFixed(1)}%` },
      ]} />

      <DataTable
        emptyMessage={loading ? 'Loading bills…' : 'No bills in this period.'}
        columns={[
          { key: 'date',     label: 'Date',      align: 'left'  },
          { key: 'ref',      label: 'Reference', align: 'left'  },
          { key: 'customer', label: 'Customer',  align: 'left'  },
          { key: 'revenue',  label: 'Revenue',   align: 'right', numeric: true, fmt: inr },
          { key: 'cost',     label: 'COGS',      align: 'right', numeric: true, fmt: inr },
          { key: 'profit',   label: 'Gross Profit', align: 'right', numeric: true,
            fmt: inr, className: signedColour },
          { key: 'margin',   label: 'Margin',    align: 'right', numeric: true,
            fmt: pct, className: signedColour },
        ]}
        rows={rows}
        getRowKey={(r) => r.ref}
        totalsRow={{ date: 'Totals', revenue: totals.totalRevenue, cost: totals.totalCost, profit: totals.totalProfit, margin: totals.blendedMargin }}
      />
      <PLTieOut from={range.start} to={range.end} revenue={totals.totalRevenue} cogs={totals.totalCost}
        note="Differences are usually sales returns in the period." />
    </div>
  );
};

export default BillWiseProfitReport;
