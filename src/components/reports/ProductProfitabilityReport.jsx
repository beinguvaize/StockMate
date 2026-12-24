import React, { useMemo } from 'react';
import { isCountableSale } from './reportUtils';
import useReportData from './useReportData';
import { loadError } from '../../lib/reportsView';
import useDateWindow from './useDateWindow';
import { useLinkedRange } from '../../lib/linkedRange';
import PLTieOut from './PLTieOut';
import PremiumReportView from './PremiumReportView';
import {
  Tag, Package, TrendingUp, TrendingDown, DollarSign,
  Percent, Award, AlertTriangle, Layers, ShoppingCart, Barcode,
} from 'lucide-react';
import { formatINR, round2 } from '../../utils/financialCalculations';

/**
 * Product Profitability Report
 * ----------------------------
 * Margin-by-SKU analysis. Joins products (cost/price master) with sales.items
 * (what was actually sold & at what price) to compute:
 *
 *   units_sold     = Σ quantity across all sales.items matching productId
 *   revenue        = Σ (quantity × price)            ← realized sale price
 *   cogs           = FIFO batch cost actually consumed + costPrice fallback
 *   gross_profit   = revenue − cogs
 *   margin_pct     = gross_profit / revenue × 100
 *   avg_sell_price = revenue / units_sold
 *
 * Caveats:
 *  - COGS uses the sale's actual FIFO batch consumption where a trail exists;
 *    only the uncovered remainder falls back to the CURRENT costPrice.
 *  - Products never sold in the date range appear with zero revenue but still
 *    show in the "Unsold Inventory" tab so you can spot dead stock.
 */

const PCT = (n) => `${(Number(n) || 0).toFixed(1)}%`;

// Classify margin tier for visual cues
const marginTier = (pct) => {
  if (pct >= 40) return { label: 'HIGH', color: 'emerald', chart: '#10b981' };
  if (pct >= 20) return { label: 'HEALTHY', color: 'sky', chart: '#0ea5e9' };
  if (pct >= 5)  return { label: 'THIN', color: 'amber', chart: '#f59e0b' };
  if (pct >= 0)  return { label: 'BREAK-EVEN', color: 'orange', chart: '#f97316' };
  return { label: 'LOSS', color: 'rose', chart: '#ef4444' };
};

const ProductProfitabilityReport = () => {
  // This calendar year (from 1 January) by default. The dated queries below passed
  // dateColumn without filters, so they read the whole table each load.
  // ?from=&to= (an Ask answer's link) opens on the answer's own dates.
  const linked = useLinkedRange();
  const win = useDateWindow('YEAR', linked);
  const { data: products, loading: productsLoading, error: rdErr1, refetch: rdRe1 } = useReportData({
    table: 'products',
    select: '*',
    // Dimension table: never date-windowed. Products created before the
    // window still have sales inside it, and would lose their cost basis.
  });

  const { data: salesRaw, loading: salesLoading, error: rdErr2, refetch: rdRe2 } = useReportData({
    table: 'sales',
    select: 'id, date, items, status, voided_at, paymentStatus',
    dateColumn: 'date', filters: win.filters,
  });
  // Voided and cancelled sales are not revenue and were being counted here.
  const sales = useMemo(() => (salesRaw || []).filter(isCountableSale), [salesRaw]);

  // FIFO truth: what each sale actually consumed, at the batch cost of that
  // moment. Using today's costPrice as COGS misstated every margin whenever
  // a product's cost moved (and costs did move — the July batch reconciles).
  const { data: consumption, error: rdErr3, refetch: rdRe3 } = useReportData({
    table: 'sale_batch_consumption',
    select: 'sale_id, product_id, qty_taken, unit_cost',
  });

  const loading = productsLoading || salesLoading;

  // --- Aggregate sales per product ---
  const perProduct = useMemo(() => {
    if (!products?.length) return [];

    // (sale, product) → actual FIFO qty + cost consumed. The covered part of
    // a line uses this; any remainder falls back to current costPrice —
    // mirroring how process_sale computes sales.totalCogs server-side.
    const fifoQty = {}; const fifoVal = {};
    (consumption || []).forEach((c) => {
      const k = `${c.sale_id}|${c.product_id}`;
      fifoQty[k] = (fifoQty[k] || 0) + Number(c.qty_taken || 0);
      fifoVal[k] = (fifoVal[k] || 0) + Number(c.qty_taken || 0) * Number(c.unit_cost || 0);
    });

    // Build product lookup
    const productById = new Map();
    const productBySku = new Map();
    const productByName = new Map();
    products.forEach((p) => {
      productById.set(p.id, p);
      if (p.sku)  productBySku.set(String(p.sku).toLowerCase(), p);
      if (p.name) productByName.set(String(p.name).toLowerCase(), p);
    });

    // Seed accumulator with every product (so dead stock shows up too)
    const acc = {};
    products.forEach((p) => {
      acc[p.id] = {
        id: p.id,
        name: p.name || '(unnamed)',
        sku: p.sku || '—',
        category: p.category || 'Uncategorized',
        stock: Number(p.stock || 0),
        cost_price: Number(p.costPrice || 0),
        selling_price: Number(p.sellingPrice || 0),
        list_margin_pct:
          Number(p.sellingPrice || 0) > 0
            ? ((Number(p.sellingPrice || 0) - Number(p.costPrice || 0)) /
                Number(p.sellingPrice || 0)) * 100
            : 0,
        units_sold: 0,
        revenue: 0,
        cogs: 0,
        num_orders: 0,
      };
    });

    // Walk sales.items
    (sales || []).forEach((s) => {
      const status = String(s.status || '').toUpperCase();
      if (status === 'CANCELLED' || status === 'VOIDED' || status === 'FAILED' || status === 'REFUNDED') return;
      const items = Array.isArray(s.items) ? s.items : [];
      items.forEach((it) => {
        const qty = Number(it?.quantity ?? it?.qty ?? 0);
        const unitPrice = Number(it?.rate ?? it?.price ?? it?.unitPrice ?? it?.sellingPrice ?? 0);
        if (qty <= 0) return;

        // Resolve product — sale items may store the product key as
        // `productId` (current POS) or `id` (legacy / van sales), then
        // fall back to SKU and name.
        let prod = it?.productId ? productById.get(it.productId) : null;
        if (!prod && it?.id)   prod = productById.get(it.id);
        if (!prod && it?.sku)  prod = productBySku.get(String(it.sku).toLowerCase());
        if (!prod && it?.name) prod = productByName.get(String(it.name).toLowerCase());
        if (!prod) return; // unknown product — skip

        const bucket = acc[prod.id];
        if (!bucket) return;

        bucket.units_sold += qty;
        bucket.revenue += qty * unitPrice;
        // Real cost: FIFO-consumed portion at its batch cost, remainder at
        // current costPrice (fallback, same as the server-side COGS rule).
        const fk = `${s.id}|${prod.id}`;
        const covered = Math.min(qty, fifoQty[fk] || 0);
        const fifoShare = (fifoQty[fk] || 0) > 0 ? (fifoVal[fk] || 0) * (covered / fifoQty[fk]) : 0;
        bucket.cogs += fifoShare + Math.max(0, qty - covered) * Number(prod.costPrice || 0);
        bucket.num_orders += 1;
      });
    });

    // Finalize derived fields
    return Object.values(acc).map((r) => {
      const gross_profit = round2(r.revenue - r.cogs);
      const margin_pct = r.revenue > 0 ? (gross_profit / r.revenue) * 100 : 0;
      const avg_sell_price = r.units_sold > 0 ? r.revenue / r.units_sold : 0;
      const tier = marginTier(margin_pct);
      return {
        ...r,
        revenue: round2(r.revenue),
        cogs: round2(r.cogs),
        gross_profit,
        margin_pct: round2(margin_pct),
        avg_sell_price: round2(avg_sell_price),
        list_margin_pct: round2(r.list_margin_pct),
        tier_label: tier.label,
        tier_color: tier.color,
      };
    });
  }, [products, sales, consumption]);

  // --- Split: active sellers vs dead stock ---
  const activeRows = useMemo(
    () => perProduct.filter((r) => r.units_sold > 0).sort((a, b) => b.gross_profit - a.gross_profit),
    [perProduct]
  );

  const deadStockRows = useMemo(
    () =>
      perProduct
        .filter((r) => r.units_sold === 0 && r.stock > 0)
        .sort((a, b) => b.stock * b.cost_price - a.stock * a.cost_price),
    [perProduct]
  );

  // --- Totals ---
  const totals = useMemo(() => {
    const revenue = activeRows.reduce((s, r) => s + r.revenue, 0);
    const cogs = activeRows.reduce((s, r) => s + r.cogs, 0);
    const gp = revenue - cogs;
    const units = activeRows.reduce((s, r) => s + r.units_sold, 0);
    const lossMakers = activeRows.filter((r) => r.margin_pct < 0).length;
    const blockbusters = [...activeRows].sort((a, b) => b.gross_profit - a.gross_profit).slice(0, 3);
    const bleeders = [...activeRows].filter((r) => r.margin_pct < 0).sort((a, b) => a.gross_profit - b.gross_profit).slice(0, 3);
    const deadCapital = deadStockRows.reduce((s, r) => s + r.stock * r.cost_price, 0);

    return {
      revenue: round2(revenue),
      cogs: round2(cogs),
      gross_profit: round2(gp),
      margin_pct: revenue > 0 ? round2((gp / revenue) * 100) : 0,
      units,
      active_skus: activeRows.length,
      loss_skus: lossMakers,
      blockbusters,
      bleeders,
      dead_capital: round2(deadCapital),
      dead_skus: deadStockRows.length,
    };
  }, [activeRows, deadStockRows]);

  // --- KPIs ---
  const kpis = useMemo(() => {
    const sparkline = activeRows.slice(0, 12).map((r) => ({ value: r.gross_profit }));
    return [
      {
        id: 'gp',
        label: 'Gross Profit',
        value: totals.gross_profit,
        trend: totals.margin_pct,
        trendDir: totals.gross_profit >= 0 ? 'up' : 'down',
        color: 'emerald',
        chartData: sparkline,
      },
      {
        id: 'margin',
        label: 'Blended Margin',
        value: `${totals.margin_pct.toFixed(1)}%`,
        trend: 0,
        trendDir: 'none',
        color: totals.margin_pct >= 20 ? 'sky' : 'amber',
        chartData: sparkline,
      },
      {
        id: 'units',
        label: 'Units Sold',
        value: totals.units,
        trend: 0,
        trendDir: 'none',
        color: 'indigo',
        chartData: activeRows.slice(0, 12).map((r) => ({ value: r.units_sold })),
      },
      {
        id: 'loss',
        label: 'Loss-making SKUs',
        value: totals.loss_skus,
        trend: totals.loss_skus,
        trendDir: totals.loss_skus > 0 ? 'up' : 'down',
        color: totals.loss_skus > 0 ? 'rose' : 'emerald',
        chartData: sparkline.slice(0, 6),
      },
    ];
  }, [totals, activeRows]);

  // --- Category rollup (for bar chart) ---
  const categoryRollup = useMemo(() => {
    const byCat = {};
    activeRows.forEach((r) => {
      if (!byCat[r.category]) byCat[r.category] = { name: r.category, revenue: 0, gross_profit: 0 };
      byCat[r.category].revenue += r.revenue;
      byCat[r.category].gross_profit += r.gross_profit;
    });
    return Object.values(byCat).sort((a, b) => b.gross_profit - a.gross_profit);
  }, [activeRows]);

  // --- Margin tier cell renderer ---
  const renderTier = (label) => {
    const tierConfig = {
      HIGH:       { bg: 'bg-good-soft', text: 'text-good-text', dot: '#10b981' },
      HEALTHY:    { bg: 'bg-info-soft',     text: 'text-info-text',     dot: '#0ea5e9' },
      THIN:       { bg: 'bg-accent-signature/10',   text: 'text-amber-text',   dot: '#f59e0b' },
      'BREAK-EVEN': { bg: 'bg-orange-50', text: 'text-orange-600', dot: '#f97316' },
      LOSS:       { bg: 'bg-bad-soft',    text: 'text-bad-text',    dot: '#ef4444' },
    };
    const c = tierConfig[label] || tierConfig.THIN;
    return (
      <div className={`inline-flex items-center gap-2 px-3 py-1 rounded-full text-[12px] font-semibold uppercase ${c.bg} ${c.text}`}>
        <div className="w-1 h-1 rounded-full" style={{ backgroundColor: c.dot }} />
        {label}
      </div>
    );
  };

  // ---- Tab 1: SKU Profitability (active sellers) ----
  const profitabilityTab = {
    id: 'SKU_PROFITABILITY',
    label: 'SKU Margin',
    icon: <Tag size={18} />,
    data: activeRows,
    loading,
    totals: {
      units_sold: totals.units,
      revenue: totals.revenue,
      cogs: totals.cogs,
      gross_profit: totals.gross_profit,
    },
    columns: [
      {
        key: 'name',
        label: 'Product',
        sortable: true,
        width: 240,
        render: (val, row) => (
          <div className="flex flex-col gap-0.5">
            <span className="font-semibold text-ink uppercase tracking-tight">{val}</span>
            <span className="text-[12px] text-body tabular-nums">{row.sku}</span>
          </div>
        ),
      },
      {
        key: 'category',
        label: 'Category',
        sortable: true,
        width: 140,
        render: (val) => <span className="text-[11.5px] font-semibold text-body uppercase">{val}</span>,
      },
      {
        key: 'units_sold',
        label: 'Units Sold',
        align: 'right',
        sortable: true,
        width: 110,
        render: (val) => <span className="font-semibold tabular-nums">{val.toLocaleString('en-IN')}</span>,
      },
      {
        key: 'avg_sell_price',
        label: 'Avg Price',
        align: 'right',
        sortable: true,
        width: 120,
        render: (val) => <span className="text-[11.5px] font-semibold text-body tabular-nums">{formatINR(val)}</span>,
      },
      {
        key: 'cost_price',
        label: 'Unit Cost',
        align: 'right',
        sortable: true,
        width: 110,
        render: (val) => <span className="text-[11.5px] text-body tabular-nums">{formatINR(val)}</span>,
      },
      {
        key: 'revenue',
        label: 'Revenue',
        type: 'currency',
        align: 'right',
        sortable: true,
        width: 140,
        render: (val) => <span className="font-semibold text-ink tabular-nums">{formatINR(val)}</span>,
      },
      {
        key: 'cogs',
        label: 'COGS',
        type: 'currency',
        align: 'right',
        sortable: true,
        width: 130,
        render: (val) => <span className="text-body tabular-nums">{formatINR(val)}</span>,
      },
      {
        key: 'gross_profit',
        label: 'Gross Profit',
        type: 'currency',
        align: 'right',
        sortable: true,
        width: 140,
        render: (val) => (
          <span className={`font-semibold tabular-nums ${val >= 0 ? 'text-good-text' : 'text-bad-text'}`}>
            {formatINR(val)}
          </span>
        ),
      },
      {
        key: 'margin_pct',
        label: 'Margin',
        align: 'right',
        sortable: true,
        width: 100,
        render: (val) => (
          <span className={`font-semibold tabular-nums ${val >= 20 ? 'text-good-text' : val >= 5 ? 'text-amber-text' : 'text-bad-text'}`}>
            {PCT(val)}
          </span>
        ),
      },
      {
        key: 'tier_label',
        label: 'Tier',
        width: 130,
        render: (val) => renderTier(val),
      },
    ],
    kpis,
    chartConfig: {
      title: 'Gross Profit by Category',
      type: 'bar',
      data: categoryRollup,
      series: [
        { key: 'gross_profit', name: 'Gross Profit', color: '#10b981' },
        { key: 'revenue', name: 'Revenue', color: 'var(--color-accent-signature)' },
      ],
    },
    detailFields: [
      { key: 'gross_profit', label: 'Gross Profit', type: 'currency', isHero: true },
      { key: 'name', label: 'Product', icon: <Package size={12} /> },
      { key: 'sku', label: 'SKU', icon: <Barcode size={12} /> },
      { key: 'category', label: 'Category', icon: <Layers size={12} /> },
      { key: 'units_sold', label: 'Units Sold', icon: <ShoppingCart size={12} /> },
      { key: 'avg_sell_price', label: 'Avg Sell Price', type: 'currency' },
      { key: 'cost_price', label: 'Current Cost', type: 'currency' },
      { key: 'selling_price', label: 'List Price', type: 'currency' },
      { key: 'revenue', label: 'Revenue', type: 'currency', icon: <DollarSign size={12} /> },
      { key: 'cogs', label: 'COGS', type: 'currency' },
      { key: 'margin_pct', label: 'Realized Margin %', icon: <Percent size={12} /> },
      { key: 'list_margin_pct', label: 'List Margin %' },
      { key: 'stock', label: 'Current Stock' },
    ],
  };

  // ---- Tab 2: Unsold Inventory ----
  const deadStockTab = {
    id: 'DEAD_STOCK',
    label: 'Dead Stock',
    icon: <AlertTriangle size={18} />,
    data: deadStockRows,
    loading,
    totals: {
      stock: deadStockRows.reduce((s, r) => s + r.stock, 0),
      capital_locked: totals.dead_capital,
    },
    columns: [
      {
        key: 'name',
        label: 'Product',
        sortable: true,
        width: 260,
        render: (val, row) => (
          <div className="flex flex-col gap-0.5">
            <span className="font-semibold text-ink uppercase tracking-tight">{val}</span>
            <span className="text-[12px] text-body tabular-nums">{row.sku}</span>
          </div>
        ),
      },
      { key: 'category', label: 'Category', sortable: true, width: 140 },
      { key: 'stock', label: 'On Hand', align: 'right', sortable: true, width: 100, render: (v) => <span className="font-semibold tabular-nums">{v}</span> },
      { key: 'cost_price', label: 'Unit Cost', type: 'currency', align: 'right', sortable: true, width: 120, render: (v) => formatINR(v) },
      {
        key: 'capital_locked',
        label: 'Capital Locked',
        align: 'right',
        sortable: true,
        width: 160,
        render: (_, row) => (
          <span className="font-semibold text-bad-text tabular-nums">
            {formatINR(row.stock * row.cost_price)}
          </span>
        ),
      },
      {
        key: 'selling_price',
        label: 'List Price',
        type: 'currency',
        align: 'right',
        sortable: true,
        width: 120,
        render: (v) => <span className="text-body tabular-nums">{formatINR(v)}</span>,
      },
    ],
    kpis: [
      {
        id: 'capital',
        label: 'Capital Locked',
        value: totals.dead_capital,
        trend: totals.dead_skus,
        trendDir: 'up',
        color: 'rose',
        chartData: deadStockRows.slice(0, 10).map((r) => ({ value: r.stock * r.cost_price })),
      },
      {
        id: 'count',
        label: 'Dead SKUs',
        value: totals.dead_skus,
        trend: 0,
        trendDir: 'none',
        color: 'amber',
        chartData: [],
      },
    ],
    chartConfig: {
      title: 'Top Capital-Locked SKUs',
      type: 'bar',
      data: deadStockRows.slice(0, 10).map((r) => ({ name: r.name, value: round2(r.stock * r.cost_price) })),
      series: [{ key: 'value', name: 'Capital Locked', color: '#ef4444' }],
    },
    detailFields: [
      { key: 'name', label: 'Product', icon: <Package size={12} /> },
      { key: 'sku', label: 'SKU', icon: <Barcode size={12} /> },
      { key: 'category', label: 'Category' },
      { key: 'stock', label: 'Units On Hand' },
      { key: 'cost_price', label: 'Unit Cost', type: 'currency' },
      { key: 'selling_price', label: 'List Price', type: 'currency' },
    ],
  };

  // Only show dead stock tab if there is any
  const tabs = deadStockRows.length > 0 ? [profitabilityTab, deadStockTab] : [profitabilityTab];

  return (
    <div>
      <PremiumReportView error={loadError(rdErr1, rdErr2, rdErr3)} onRetry={() => { rdRe1(); rdRe2(); rdRe3(); }} dateWindow={win} title="Product Profitability" subtitle={linked ? win.subtitle : undefined} tabs={tabs} />
      {/* all-time report — reconcile against the P&L over all time */}
      <PLTieOut from="2000-01-01" to="2100-01-01" revenue={totals.revenue} cogs={totals.cogs}
        note="SKU rows are pre-discount — small differences are bill discounts and returns." />
    </div>
  );
};

export default ProductProfitabilityReport;
