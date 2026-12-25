/**
 * ClientStatementReport — per-client chronological ledger:
 * sales + invoices + payments with running balance.
 */
import React, { useState, useMemo, useEffect } from 'react';
import {
  UserCircle, TrendingUp, DollarSign, Clock, Search,
  ArrowUpRight, ArrowDownRight,
} from 'lucide-react';
import useReportData from './useReportData';
import { loadError } from '../../lib/reportsView';
import ReportHeader from './ReportHeader';
import { KPI, SectionHead } from './ReportBits';
import { presetRange } from './reportUtils';
import { formatCurrency } from '../../lib/utils';
import { useTenant } from '../../context/TenantContext';
import { shadowStatementReport } from '../../lib/rustcore/statementShadow';
import { clientStatementRows, statementPeriod } from './clientStatementFigures';

const TYPE_STYLE = {
  SALE:    { bg: 'bg-good-soft', text: 'text-good-text', label: 'Sale' },
  INVOICE: { bg: 'bg-info-soft',    text: 'text-info-text',    label: 'Invoice' },
  PAYMENT: { bg: 'bg-accent-signature/10',  text: 'text-amber-text',  label: 'Payment' },
};

// The header and every row share one set of columns. On paper they are narrower,
// so that all six fit an A4 page upright.
const COLS = 'grid grid-cols-[90px_80px_1fr_110px_110px_120px] gap-4 px-4 print:grid-cols-[72px_76px_1fr_96px_96px_116px] print:gap-2 print:px-2';

const ClientStatementReport = () => {
  const [preset, setPreset]       = useState('TODAY');
  const [range,  setRange]        = useState(() => presetRange('TODAY'));
  const [customStart, setCustomStart] = useState('');
  const [customEnd,   setCustomEnd]   = useState('');
  const [showCustom,  setShowCustom]  = useState(false);
  const [clientId, setClientId]   = useState('');
  const [search,   setSearch]     = useState('');

  const dateFilters = useMemo(() => ({ dateRange: range }), [range]);

  // Every invoice of the client, of any date: the period goes by invoice date
  // (statementPeriod), and a sale invoiced for another period is left to it.
  const invoiceFilters = useMemo(() => ({ client_id: clientId || 'none' }), [clientId]);

  // Data fetching
  const { data: clients,  loading: cLoading, error: rdErr1, refetch: rdRe1 } = useReportData({ table: 'clients',         select: 'id, name, phone, outstanding_balance' });
  const { data: salesRaw,    loading: sLoading, error: rdErr2, refetch: rdRe2 } = useReportData({ table: 'sales',            select: 'id, date, totalAmount, paidAmount, paymentMethod, customerInfo, shopId, status, paymentStatus, voided_at', dateColumn: 'date', filters: dateFilters });
  const { data: invoicesRaw, loading: iLoading, error: rdErr3, refetch: rdRe3 } = useReportData({ table: 'invoices',      select: 'id, invoice_number, client_id, client_name, grand_total, paid_amount, payment_status, status, date, invoice_date, sale_id', filters: invoiceFilters });

  const loading = cLoading || sLoading || iLoading;

  const applyPreset = (id) => {
    setPreset(id);
    if (id !== 'CUSTOM') { setRange(presetRange(id)); setShowCustom(false); }
    else setShowCustom(true);
  };

  const applyCustom = () => {
    if (customStart && customEnd) { setRange({ start: customStart, end: customEnd }); setShowCustom(false); }
  };

  // Filter clients by search
  const filteredClients = useMemo(() =>
    clients.filter(c => c.name?.toLowerCase().includes(search.toLowerCase())),
    [clients, search]
  );

  const selectedClient = useMemo(() =>
    clients.find(c => c.id === clientId) || null,
    [clients, clientId]
  );

  // Build ledger rows for selected client
  const { sales, invoices } = useMemo(() => statementPeriod(salesRaw, invoicesRaw, range), [salesRaw, invoicesRaw, range]);
  const { ledgerRows, kpis } = useMemo(() => clientStatementRows(clientId, sales, invoices), [clientId, sales, invoices]);

  // The Rust core's second opinion (lib/rustcore/statementShadow): shows and changes nothing.
  const { currentTenantId } = useTenant();
  const statementRead = !!clientId && !loading && !rdErr2 && !rdErr3;
  useEffect(() => {
    if (statementRead) shadowStatementReport(currentTenantId, clientId, sales, invoices, ledgerRows, kpis);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [statementRead, ledgerRows]);

  const exportCSV = () => {
    const name = selectedClient?.name || 'client';
    const rows = [
      ['Date','Type','Reference','Debit','Credit','Balance'],
      ...ledgerRows.map(r => [r.date, r.type, r.ref, r.debit || '', r.credit || '', r.balance]),
    ];
    const csv  = rows.map(r => r.map(v => `"${v ?? ''}"`).join(',')).join('\n');
    const blob = new Blob([csv], { type: 'text/csv' });
    const url  = URL.createObjectURL(blob);
    const a    = document.createElement('a'); a.href = url;
    a.download = `statement_${name.replace(/\s+/g,'_')}_${range.start}_${range.end}.csv`;
    a.click(); URL.revokeObjectURL(url);
  };

  return (
    <div className="client-statement-print space-y-4 pb-16 print:pb-0">
      <ReportHeader error={loadError(rdErr1, rdErr2, rdErr3)} onRetry={() => { rdRe1(); rdRe2(); rdRe3(); }}
        title="Client Statement"
        subtitle={range.start === range.end ? range.start : `${range.start} → ${range.end}`}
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

      {/* Client Picker (not on paper: the table's title names the client) */}
      <div className="no-print bg-surface rounded-[14px] border border-line p-4">
        <SectionHead title="Select Client" sub="search by name" />
        <div className="relative max-w-sm">
          <Search size={14} className="absolute left-3 top-1/2 -translate-y-1/2 text-body" />
          <input
            type="text"
            placeholder="Search clients..."
            value={search}
            onChange={e => setSearch(e.target.value)}
            className="w-full pl-9 pr-4 py-2.5 bg-surface border border-border rounded-xl text-sm font-medium outline-none focus:ring-2 focus:ring-accent-signature/20"
          />
        </div>
        {!selectedClient && (
          <div className="mt-2 bg-surface border border-border rounded-xl max-h-64 overflow-y-auto">
            {cLoading
              ? <div className="p-4 text-xs text-body">Loading...</div>
              : clients.length === 0
              ? <div className="p-4 text-xs text-body">No clients yet</div>
              : filteredClients.length === 0
              ? <div className="p-4 text-xs text-body">No clients match "{search}"</div>
              : filteredClients.map(c => (
                <button key={c.id} onClick={() => { setClientId(c.id); setSearch(''); }}
                  className={`w-full flex items-center gap-3 px-4 py-3 hover:bg-tile/60 transition-colors text-left border-b border-line last:border-0 ${clientId === c.id ? 'bg-accent-signature/5' : ''}`}>
                  <div className="w-8 h-8 rounded-full bg-accent-signature/10 flex items-center justify-center shrink-0">
                    <span className="text-[11.5px] font-semibold text-amber-text">{(c.name?.[0] || '?').toUpperCase()}</span>
                  </div>
                  <div>
                    <div className="text-sm font-semibold text-ink">{c.name}</div>
                    {c.phone && <div className="text-[11.5px] text-body">{c.phone}</div>}
                  </div>
                  <div className="ml-auto text-xs font-semibold text-bad-text tabular-nums">
                    {formatCurrency(c.outstanding_balance || 0)}
                  </div>
                </button>
              ))
            }
          </div>
        )}
        {selectedClient && !search && (
          <div className="mt-3 flex items-center gap-3 p-3 bg-accent-signature/5 rounded-xl border border-accent-signature/10">
            <div className="w-9 h-9 rounded-full bg-accent-signature/15 flex items-center justify-center shrink-0">
              <span className="text-[12px] font-semibold text-amber-text">{(selectedClient.name?.[0] || '?').toUpperCase()}</span>
            </div>
            <div className="flex-1">
              <div className="text-sm font-semibold text-ink">{selectedClient.name}</div>
              {selectedClient.phone && <div className="text-[11.5px] text-body">{selectedClient.phone}</div>}
            </div>
            <button onClick={() => setClientId('')}
              className="text-[11.5px] font-semibold text-body hover:text-bad-text transition-colors px-2 py-1 rounded-pill hover:bg-bad-soft">
              Change
            </button>
          </div>
        )}
      </div>

      {/* KPIs — only after client selected */}
      {selectedClient && (
        <>
          <div className="grid grid-cols-1 sm:grid-cols-3 gap-3">
            <KPI label="Total Billed"    loading={loading} value={formatCurrency(kpis.billed)}      icon={TrendingUp}   color="var(--color-accent-signature)" />
            <KPI label="Total Paid"      loading={loading} value={formatCurrency(kpis.paid)}        icon={DollarSign}   color="#10b981" />
            <KPI label="Outstanding"     loading={loading} value={formatCurrency(kpis.outstanding)}  icon={Clock}        color="#ef4444" />
          </div>

          {/* Ledger Table */}
          <div className="bg-surface rounded-[14px] border border-line overflow-hidden print:overflow-visible">
            <div className="px-4 pt-3.5 pb-3 border-b border-line flex items-center justify-between">
              <SectionHead title={`${selectedClient.name} — Ledger`} sub={`${ledgerRows.length} entries`} />
            </div>

            {loading ? (
              <div className="p-4 space-y-3">
                {[...Array(6)].map((_, i) => <div key={i} className="h-10 bg-tile animate-pulse rounded-xl" />)}
              </div>
            ) : ledgerRows.length === 0 ? (
              <div className="py-16 text-center text-sm text-body">No data for selected period</div>
            ) : (
              <div>
                {/* Small screens scroll the table sideways; on paper it fits the page as before. */}
                <div role="region" aria-label="Statement entries" tabIndex={0}
                  className="overflow-x-auto focus-visible:-outline-offset-2! print:overflow-visible print:outline-none!">
                <div className="min-w-[770px] print:min-w-0">
                {/* Table header */}
                <div className={`${COLS} py-2 bg-tile border-b border-line`}>
                  {['Date','Type','Reference','Debit','Credit','Balance'].map(h => (
                    <span key={h} className="font-tight text-[12px] font-semibold text-mute">{h}</span>
                  ))}
                </div>
                {ledgerRows.map((row, i) => {
                  const ts = TYPE_STYLE[row.type] || TYPE_STYLE.SALE;
                  return (
                    <div key={i} className={`${COLS} py-3.5 items-center border-b border-line print:break-inside-avoid hover:bg-tile/40 transition-colors`}>
                      <span className="text-xs font-semibold text-ink-2 tabular-nums">{row.date}</span>
                      <span className={`inline-flex px-2 py-0.5 rounded-full text-[12px] font-semibold w-fit ${ts.bg} ${ts.text}`}>{ts.label}</span>
                      <span className="text-xs font-semibold text-ink truncate tabular-nums print:overflow-visible print:whitespace-normal print:break-words">{row.ref}</span>
                      <span className={`text-xs font-semibold tabular-nums ${row.debit > 0 ? 'text-bad-text' : 'text-body'}`}>
                        {row.debit > 0 ? formatCurrency(row.debit) : '—'}
                      </span>
                      <span className={`text-xs font-semibold tabular-nums ${row.credit > 0 ? 'text-good-text' : 'text-body'}`}>
                        {row.credit > 0 ? formatCurrency(row.credit) : '—'}
                      </span>
                      <span className={`text-xs font-semibold tabular-nums ${row.balance > 0 ? 'text-bad-text' : row.balance < 0 ? 'text-good-text' : 'text-body'}`}>
                        {formatCurrency(Math.abs(row.balance))}{row.balance < 0 ? ' Cr' : row.balance > 0 ? ' Dr' : ''}
                      </span>
                    </div>
                  );
                })}
                </div>
                </div>
                {/* Closing balance */}
                <div className="flex justify-end gap-8 px-4 py-3.5 print:break-inside-avoid border-t border-line bg-tile/30">
                  <span className="text-[11.5px] font-semibold text-body uppercase tracking-[0.07em]">Closing Balance</span>
                  {ledgerRows.length > 0 && (
                    <span className={`text-sm font-semibold tabular-nums ${ledgerRows[ledgerRows.length-1].balance > 0 ? 'text-bad-text' : 'text-good-text'}`}>
                      {formatCurrency(Math.abs(ledgerRows[ledgerRows.length-1].balance))}
                      {ledgerRows[ledgerRows.length-1].balance > 0 ? ' Dr' : ' Cr'}
                    </span>
                  )}
                </div>
              </div>
            )}
          </div>
        </>
      )}

      {!selectedClient && !cLoading && (
        <div className="py-20 text-center text-sm text-body bg-surface rounded-[14px] border border-line">
          <UserCircle size={32} className="mx-auto mb-3 text-body" />
          Select a client above to view their statement
        </div>
      )}
    </div>
  );
};

export default ClientStatementReport;
