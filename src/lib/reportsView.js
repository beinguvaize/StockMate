/**
 * Reports view rules (web redesign, approved mockups reports-01 to 29).
 *
 * Presentation only. Nothing here computes a figure a report shows: the
 * catalogue is the list of reports the hub offered before the redesign (same
 * ids, groups, labels and permissions), and the table helpers are the search,
 * sort and paging ReportTable did inline, moved here unchanged so they can be
 * tested.
 */

export const REPORT_GROUPS = [
  { key: 'OPERATIONAL', label: 'Operations' },
  { key: 'ACCOUNTING', label: 'Accounting' },
  { key: 'COMPLIANCE', label: 'GST' },
];

/** Every report, in the order the hub listed them. `blurb` is the line the
 *  home cards carry (reports-03).
 *
 *  `plan` is the reports split (owner, 16 Dec; Director, 17 Dec): GROWTH =
 *  basic (run the day, file GST, Profit & Loss), PRO = detailed (analysis
 *  and full accounts), opened by the `reports_detailed` plan feature.
 *  `module` ties a report to a module instead (Deliveries = vehicles, Staff
 *  & Payroll = payroll, which keeps the Growth grandfather rule). The Reports
 *  module itself is Growth and up, so FREE never reaches this list. */
export const REPORT_CATALOGUE = [
  // Operations
  { id: 'BUSINESS', group: 'OPERATIONAL', label: 'Business Report', blurb: 'Did we make money, sales, cash position', permission: 'sales', plan: 'GROWTH' },
  { id: 'DAILY_SALES', group: 'OPERATIONAL', label: 'Daily Sales', blurb: 'Every bill by day, with filters', permission: 'sales', plan: 'GROWTH' },
  { id: 'INVENTORY', group: 'OPERATIONAL', label: 'Inventory', blurb: 'Stock value, dead and idle stock', permission: 'inventory', plan: 'GROWTH' },
  { id: 'PROFITABILITY', group: 'OPERATIONAL', label: 'Product Margins', blurb: 'Margin per item, loss makers', permission: 'inventory', plan: 'PRO' },
  { id: 'LOGISTICS', group: 'OPERATIONAL', label: 'Deliveries', blurb: 'Vehicles and territories', permission: 'inventory', plan: 'PRO', module: 'vehicles' },
  { id: 'HR', group: 'OPERATIONAL', label: 'Staff & Payroll', blurb: 'Staff, salaries, pay runs', permission: 'reports', plan: 'PRO', module: 'payroll' },
  { id: 'CLIENTS', group: 'OPERATIONAL', label: 'Clients', blurb: 'Outstanding and credit use', permission: 'clients', plan: 'GROWTH' },
  { id: 'EXPENSES', group: 'OPERATIONAL', label: 'Expenses', blurb: 'Spending by category', permission: 'expenses', plan: 'GROWTH' },
  { id: 'CLIENT_STATEMENT', group: 'OPERATIONAL', label: 'Client Statement', blurb: 'One client, bills and payments', permission: 'clients', plan: 'GROWTH' },
  { id: 'BILL_PROFIT', group: 'OPERATIONAL', label: 'Bill Profit', blurb: 'Profit on every bill', permission: 'sales', plan: 'PRO' },
  { id: 'LOW_STOCK', group: 'OPERATIONAL', label: 'Low Stock', blurb: 'Items at or below reorder level', permission: 'inventory', plan: 'GROWTH' },
  { id: 'EXPIRY', group: 'OPERATIONAL', label: 'Expiry Tracking', blurb: 'Batches near expiry, write off', permission: 'inventory', plan: 'GROWTH' },
  { id: 'UNVERIFIED_COST', group: 'OPERATIONAL', label: 'Unverified Cost', blurb: 'Stock whose cost nobody confirmed', permission: 'inventory', plan: 'GROWTH' },
  { id: 'IMEI_SERIAL', group: 'OPERATIONAL', label: 'IMEI / Serial', blurb: 'Serial numbers sold', permission: 'inventory', plan: 'GROWTH' },
  { id: 'SALES_BY_PARTY', group: 'OPERATIONAL', label: 'Sales by Party', blurb: 'Sales and purchases per party', permission: 'sales', plan: 'PRO' },
  { id: 'PARTY_PROFIT', group: 'OPERATIONAL', label: 'Party Profit', blurb: 'Profit per customer', permission: 'reports', plan: 'PRO' },
  { id: 'CATEGORY_PROFIT', group: 'OPERATIONAL', label: 'Category Profit', blurb: 'Profit per category', permission: 'inventory', plan: 'PRO' },
  { id: 'ALL_TRANSACTIONS', group: 'OPERATIONAL', label: 'All Transactions', blurb: 'Every rupee in and out', permission: 'reports', plan: 'PRO' },
  { id: 'ITEM_PARTY', group: 'OPERATIONAL', label: 'Item × Party', blurb: 'Who buys what', permission: 'sales', plan: 'PRO' },
  { id: 'PRODUCT_SALES', group: 'OPERATIONAL', label: 'Product Sales', blurb: 'One item, buyers and trend', permission: 'sales', plan: 'PRO' },
  { id: 'PRODUCT_MOVEMENT', group: 'OPERATIONAL', label: 'Fast / Slow Movers', blurb: 'What sells, what sits', permission: 'inventory', plan: 'PRO' },
  { id: 'PURCHASES', group: 'OPERATIONAL', label: 'Purchases', blurb: 'Bought by supplier and item', permission: 'purchases', plan: 'GROWTH' },
  // Accounting
  { id: 'BALANCE_SHEET', group: 'ACCOUNTING', label: 'Balance Sheet', blurb: 'Assets, liabilities, equity', permission: 'reports', plan: 'PRO' },
  { id: 'TRIAL_BALANCE', group: 'ACCOUNTING', label: 'Trial Balance', blurb: 'Debits and credits by account', permission: 'reports', plan: 'PRO' },
  { id: 'GENERAL_LEDGER', group: 'ACCOUNTING', label: 'General Ledger', blurb: 'Every journal entry', permission: 'reports', plan: 'PRO' },
  { id: 'CASH_FLOW', group: 'ACCOUNTING', label: 'Cash Flow', blurb: 'Operating, investing, financing', permission: 'reports', plan: 'PRO' },
  { id: 'AR_AGING', group: 'ACCOUNTING', label: 'Customer Aging', blurb: 'What customers owe, by age', permission: 'clients', plan: 'GROWTH' },
  { id: 'AP_AGING', group: 'ACCOUNTING', label: 'Supplier Aging', blurb: 'What you owe, by age', permission: 'inventory', plan: 'GROWTH' },
  { id: 'BUDGET_ACTUAL', group: 'ACCOUNTING', label: 'Budget vs Actual', blurb: 'Plan against what happened', permission: 'reports', plan: 'PRO' },
  { id: 'YOY', group: 'ACCOUNTING', label: 'Year Comparison', blurb: 'This year against last', permission: 'reports', plan: 'PRO' },
  { id: 'FINANCIALS', group: 'ACCOUNTING', label: 'Profit & Loss', blurb: 'Revenue, costs, net profit', permission: 'reports', plan: 'GROWTH' },
  // GST
  { id: 'GSTR1', group: 'COMPLIANCE', label: 'GSTR-1', blurb: 'Outward supplies, HSN, documents', permission: 'reports', plan: 'GROWTH' },
  { id: 'GSTR3B', group: 'COMPLIANCE', label: 'GSTR-3B', blurb: 'Monthly summary, set-off, ITC ledger', permission: 'reports', plan: 'GROWTH' },
  { id: 'PURCHASE_REGISTER', group: 'COMPLIANCE', label: 'Purchase Register', blurb: 'Bills with GST for ITC', permission: 'reports', plan: 'GROWTH' },
  { id: 'GSTR2B_RECON', group: 'COMPLIANCE', label: 'GSTR-2B Reconciliation', blurb: 'Match the portal 2B to your bills', permission: 'reports', plan: 'GROWTH' },
];

/** The reports this person may open (the same `view` check as before). */
export function visibleReports(hasPermission, catalogue = REPORT_CATALOGUE) {
  const can = typeof hasPermission === 'function' ? hasPermission : () => true;
  return catalogue.filter((r) => can(r.permission, 'view'));
}

/** { OPERATIONAL: [...], ACCOUNTING: [...], COMPLIANCE: [...] } */
export function groupReports(reports) {
  const groups = { OPERATIONAL: [], ACCOUNTING: [], COMPLIANCE: [] };
  (reports || []).forEach((r) => { if (groups[r.group]) groups[r.group].push(r); });
  return groups;
}

/** The group chips: only groups with at least one report, with their count. */
export function groupChips(grouped) {
  return REPORT_GROUPS
    .map((g) => ({ key: g.key, label: g.label, count: (grouped?.[g.key] || []).length }))
    .filter((g) => g.count > 0);
}

export const groupLabel = (key) => REPORT_GROUPS.find((g) => g.key === key)?.label || '';

/** The picker's search, as before: label contains the text, any case. */
export function matchReports(reports, query) {
  const q = String(query || '').toLowerCase();
  return (reports || []).filter((r) => r.label.toLowerCase().includes(q));
}

/** The home page's search (new): label or the card's line. */
export function searchCatalogue(reports, query) {
  const q = String(query || '').trim().toLowerCase();
  if (!q) return reports || [];
  return (reports || []).filter((r) =>
    r.label.toLowerCase().includes(q) || String(r.blurb || '').toLowerCase().includes(q));
}

/** A ?tab= link resolves only to a report this person can open. */
export const findReport = (reports, id) => (reports || []).find((r) => r.id === id) || null;

/**
 * The message a failed load shows. Takes any number of hook errors (string,
 * Error or Supabase error object) and returns the first, or null when none
 * failed. A report with a message renders its error state instead of figures,
 * so a failed load never reads as ₹0.
 */
export function loadError(...errors) {
  for (const e of errors.flat()) {
    if (!e) continue;
    if (typeof e === 'string') return e;
    if (e.message) return String(e.message);
    return 'Could not load this report';
  }
  return null;
}

/* ── Figures on KPI cards (moved from PremiumReportView, unchanged) ───────── */

const MONEY_RE = /value|revenue|profit|capital|payroll|disburs|outstanding|magnitude|burn|salary|\brev\b|balance|amount|spend|yield|cost/i;

export const formatCompact = (val, formatCurrency) => {
  if (val >= 10000000) return `₹${(val / 10000000).toFixed(2)}Cr`;
  if (val >= 100000) return `₹${(val / 100000).toFixed(2)}L`;
  return formatCurrency(val);
};

export const kpiDisplay = (label, value, formatCurrency) => {
  if (typeof value !== 'number') return value;
  return MONEY_RE.test(label || '') ? formatCompact(value, formatCurrency) : value.toLocaleString('en-IN');
};

/* ── Table search / sort / paging (moved from ReportTable, unchanged) ─────── */

/** A search term as literal text inside a RegExp ("(" is not a group). */
export const escapeRegExp = (s) => String(s ?? '').replace(/[.*+?^${}()|[\]\\/]/g, '\\$&');

/**
 * Split text around each case-insensitive match of the search term, for the
 * highlight. The term is literal text: typing "(" used to throw "Invalid
 * regular expression" and take the whole report down.
 */
export function highlightParts(text, term) {
  const str = String(text ?? '');
  if (!term) return [str];
  return str.split(new RegExp(`(${escapeRegExp(term)})`, 'gi'));
}

export function filterRows(data, search) {
  if (!search) return data;
  const lower = search.toLowerCase();
  return data.filter((row) => Object.values(row).some((val) => String(val).toLowerCase().includes(lower)));
}

export function sortRows(rows, sortKey, sortDir) {
  if (!sortKey || !sortDir) return rows;
  return [...rows].sort((a, b) => {
    const aVal = a[sortKey];
    const bVal = b[sortKey];
    if (aVal === bVal) return 0;
    const res = aVal > bVal ? 1 : -1;
    return sortDir === 'asc' ? res : -res;
  });
}

/** Clicking a sortable head: asc → desc → off. Returns { key, dir }. */
export function nextSort({ key, dir }, clicked) {
  if (key === clicked) {
    if (dir === 'asc') return { key, dir: 'desc' };
    if (dir === 'desc') return { key: '', dir: null };
    return { key, dir: 'asc' };
  }
  return { key: clicked, dir: 'asc' };
}

export function pageRows(rows, page, pageSize) {
  const start = (page - 1) * pageSize;
  return rows.slice(start, start + pageSize);
}

export const pageCount = (n, pageSize) => Math.ceil(n / pageSize);

/** "25 of 1,946 records" under a table, as drawn. */
export function recordsLine(shown, total, noun = 'records') {
  const f = (n) => Number(n || 0).toLocaleString('en-IN');
  return `${f(shown)} of ${f(total)} ${noun}`;
}

/** The plan feature that opens the PRO (detailed) reports. */
export const DETAILED_FEATURE = 'reports_detailed';

/**
 * Is this report locked for this shop? Returns null when it opens, else
 * { plan } for the lock screen. `can.detailed` is hasFeature(plan in effect,
 * 'reports_detailed') (a trial is PRO, so it sees everything);
 * `can.module(key)` is the module gate (TenantContext.isModuleAllowed).
 */
export function reportLock(report, can = {}) {
  if (!report) return null;
  if (report.module) {
    const allowed = typeof can.module === 'function' ? can.module(report.module) : true;
    return allowed ? null : { plan: report.plan || 'PRO' };
  }
  if (report.plan === 'PRO' && can.detailed === false) return { plan: 'PRO' };
  return null;
}
