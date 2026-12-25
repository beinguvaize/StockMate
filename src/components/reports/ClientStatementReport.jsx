/**
 * ClientStatementReport — one customer's account over a period: the balance it
 * opens with, bills, payments, returns and money paid back, and the balance
 * after each. The rows and figures are those of the customer's account page.
 */
import React, { useState, useMemo, useEffect, useCallback } from 'react';
import {
  UserCircle, TrendingUp, DollarSign, Clock, Search,
  ArrowUpRight, ArrowDownRight, Printer,
} from 'lucide-react';
import useReportData from './useReportData';
import { loadError } from '../../lib/reportsView';
import ReportHeader from './ReportHeader';
import { ReportButton } from './frame';
import { KPI, SectionHead } from './ReportBits';
import StatementViewer from '../clients/StatementViewer';
import { presetRange } from './reportUtils';
import { formatCurrency, todayISOInAppTZ } from '../../lib/utils';
import { useTenant } from '../../context/TenantContext';
import { supabase } from '../../lib/supabase';
import { buildClientStatement } from '../../lib/clientStatement';
import { ledgerWindow } from '../../lib/clientView';
import { readSaleReceipts } from '../../lib/saleReceipts';
import { shadowCustomerStatement } from '../../lib/rustcore/statementShadow';

const TYPE_STYLE = {
  SALE:    { bg: 'bg-good-soft', text: 'text-good-text', label: 'Sale' },
  INVOICE: { bg: 'bg-info-soft',    text: 'text-info-text',    label: 'Invoice' },
  PAYMENT: { bg: 'bg-accent-signature/10',  text: 'text-amber-text',  label: 'Payment' },
  RETURN:  { bg: 'bg-tile',      text: 'text-ink-2',  label: 'Return' },
  REFUND:  { bg: 'bg-out-soft',  text: 'text-out',    label: 'Paid back' },
  OPENING: { bg: 'bg-tile',      text: 'text-ink-2',  label: 'Opening' },
};
const LIVE = { deleted_at: null };
/** 100 owed is "Dr", 100 in the customer's favour "Cr"; nothing either way has neither. */
const side = (balance) => (balance >= 0.005 ? ' Dr' : balance <= -0.005 ? ' Cr' : '');

// The header and every row share one set of columns. On paper they are narrower,
// so that all six fit an A4 page upright.
const COLS = 'grid grid-cols-[90px_80px_1fr_110px_110px_120px] gap-4 px-4 print:grid-cols-[78px_74px_1fr_104px_104px_126px] print:gap-2 print:px-2';

const ClientStatementReport = () => {
  const [preset, setPreset]       = useState('TODAY');
  const [range,  setRange]        = useState(() => presetRange('TODAY'));
  const [customStart, setCustomStart] = useState('');
  const [customEnd,   setCustomEnd]   = useState('');
  const [showCustom,  setShowCustom]  = useState(false);
  const [clientId, setClientId]   = useState('');
  const [search,   setSearch]     = useState('');
  const [viewing,  setViewing]    = useState(false);
  const closeSheet = useCallback(() => setViewing(false), []);

  // Everything of the chosen client and of no other, of every date: a change of
  // period reads nothing again.
  // "Change" keeps the last one's until another is chosen. Before the first is chosen
  // nothing is asked.
  const [readFor, setReadFor] = useState('');
  const enabled = !!readFor;
  const mine = useMemo(() => ({ client_id: readFor }), [readFor]);
  const bought = useMemo(() => ({ shopId: readFor }), [readFor]);

  // The cash book's rows of those bills: they say on which day money came in.
  const { currentTenantId, businessProfile } = useTenant();
  const [taken, setTaken] = useState({ of: null, rows: [], error: null });
  const withReceipts = async (bills) => {
    if (!readFor) return null;
    const rows = await readSaleReceipts(supabase, currentTenantId, bills.map((s) => s.id));
    return () => setTaken({ of: bills, rows, error: null });
  };

  // Data fetching
  const { data: clients, loading: cLoading, error: rdErr1, refetch: rdRe1 } = useReportData({ table: 'clients', select: 'id, name, phone, address, gstin, outstanding_balance' });
  const { data: sales, loading: sLoading, error: rdErr2, refetch: rdRe2 } = useReportData({ table: 'sales', select: 'id, date, created_at, sold_at, totalAmount, paidAmount, paymentMethod, paymentStatus, status, shopId, voided_at', enabled, filters: bought, withRows: withReceipts });
  const { data: invoices, loading: iLoading, error: rdErr3, refetch: rdRe3 } = useReportData({ table: 'invoices', select: 'id, invoice_number, client_id, grand_total, paid_amount, payment_status, status, invoice_date, created_at, sale_id', enabled, filters: mine });
  const { data: payments, loading: pLoading, error: rdErr4, refetch: rdRe4 } = useReportData({ table: 'client_payments', select: 'id, client_id, amount, date, payment_method, notes, created_at, allocated_to', enabled, filters: mine });
  const { data: salesReturns, loading: rLoading, error: rdErr5, refetch: rdRe5 } = useReportData({ table: 'sales_returns', select: 'id, client_id, sale_id, date, created_at, total_amount', enabled, filters: mine });
  const { data: refunds, loading: fLoading, error: rdErr6, refetch: rdRe6 } = useReportData({ table: 'client_refunds', select: 'id, client_id, return_id, amount, method, date, notes, created_at', enabled, filters: mine, nullFilters: LIVE });

  useEffect(() => {
    if (taken.of === sales || !clientId || sLoading || rdErr2 || sales.some((s) => s.shopId !== clientId)) return undefined;
    let here = true;
    readSaleReceipts(supabase, currentTenantId, sales.map((s) => s.id))
      .then((rows) => { if (here) setTaken({ of: sales, rows, error: null }); })
      .catch((err) => {
        console.error('[client statement] cash book rows:', err);
        if (here) setTaken({ of: sales, rows: [], error: err?.message || 'The payments of these bills could not be read.' });
      });
    return () => { here = false; };
  }, [clientId, currentTenantId, sales, sLoading, rdErr2, taken.of]);
  const rdErr7 = taken.of === sales ? taken.error : null;

  const failed = loadError(rdErr1, rdErr2, rdErr3, rdErr4, rdErr5, rdErr6, rdErr7);

  // Rows of the customer chosen before are never this one's.
  const ofAnother = sales.some((s) => s.shopId !== clientId) || [invoices, payments, salesReturns, refunds].some((rows) => rows.some((r) => r.client_id !== clientId));
  const loading = cLoading || (!!clientId && (ofAnother || sLoading || iLoading || pLoading || rLoading || fLoading || taken.of !== sales));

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

  // The customer's account, worked out where the account page's is
  // (lib/clientStatement, lib/clientView), up to the period's last day.
  const account = useMemo(() => ({
    client: selectedClient, sales, invoices, salesReturns, refunds, saleReceipts: taken.rows,
    paymentHistory: payments,
  }), [selectedClient, sales, invoices, salesReturns, refunds, taken, payments]);
  const allRows = useMemo(() => buildClientStatement({ ...account, includeSettled: true }), [account]);
  const win = useMemo(() => ledgerWindow(allRows, range.start, range.end), [allRows, range]);
  const ledgerRows = useMemo(() => [
    ...(win.hiddenBefore > 0 ? [{ id: 'opening', date: range.start, type: 'OPENING', description: 'Opening balance', balance: win.opening }] : []),
    ...win.inRange.map((r) => ({ ...r, date: String(r.date || '').slice(0, 10), debit: r.debit || r.paidBack || 0 })),
  ], [win, range]);
  const receivedNote = [
    win.inRange.some((r) => r.type === 'RETURN') && 'with returns',
    win.paidBack > 0 && `paid back ${formatCurrency(win.paidBack)}`,
  ].filter(Boolean).join(', ');

  // The Rust core's second opinion (lib/rustcore/statementShadow): shows and changes
  // nothing. It has no last day, so it is asked about the account from the first day on.
  const statementRead = !!selectedClient && !loading && !failed;
  useEffect(() => {
    if (statementRead) shadowCustomerStatement(currentTenantId, account, range.start, allRows, ledgerWindow(allRows, range.start));
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [statementRead, allRows, range]);

  // On paper the shop heads the sheet, with the words of the account statement's.
  const shopName = businessProfile?.businessName || businessProfile?.name || '';
  const shopGst = businessProfile?.gst_no || businessProfile?.gstin || '';

  const closing = `${formatCurrency(Math.abs(win.closing))}${side(win.closing)}`;
  const closingTone = side(win.closing) === ' Dr' ? 'text-bad-text' : 'text-good-text';

  const exportCSV = () => {
    const name = selectedClient?.name || 'client';
    const two = (n) => (Math.round(n * 100) / 100 || 0).toFixed(2); // `|| 0`: never "-0.00"
    const rows = [
      ['Date','Type','Reference','Debit','Credit','Balance'],
      ...ledgerRows.map(r => [r.date, TYPE_STYLE[r.type].label, r.description, r.debit ? two(r.debit) : '', r.credit ? two(r.credit) : '', two(r.balance)]),
    ];
    const csv  = rows.map(r => r.map(v => `"${String(v ?? '').replace(/"/g, '""')}"`).join(',')).join('\n');
    const blob = new Blob([csv], { type: 'text/csv' });
    const url  = URL.createObjectURL(blob);
    const a    = document.createElement('a'); a.href = url;
    a.download = `statement_${name.replace(/\s+/g,'_')}_${range.start}_${range.end}.csv`;
    a.click(); URL.revokeObjectURL(url);
  };

  return (
    <div className="client-statement-print space-y-4 pb-16 print:pb-0">
      {selectedClient && !failed && !loading && (
        <div data-paper-head className="hidden print:block border-b border-line pb-2">
          <div className="text-base font-semibold text-ink">{shopName}</div>
          <div className="text-xs text-ink-2">{[shopGst && `GSTIN ${shopGst}`, 'Statement of account'].filter(Boolean).join(' · ')}</div>
        </div>
      )}
      <ReportHeader error={failed} onRetry={() => { rdRe1(); rdRe2(); rdRe3(); rdRe4(); rdRe5(); rdRe6(); }}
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
        actions={statementRead && <ReportButton tone="ghost" icon={Printer} onClick={() => setViewing(true)}>Print statement</ReportButton>}
        onExport={statementRead ? exportCSV : undefined}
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
                <button key={c.id} onClick={() => { setClientId(c.id); setReadFor(c.id); setSearch(''); }}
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

      {/* Figures only when every read has answered: a statement from part of the rows is a wrong one. */}
      {selectedClient && !failed && (
        <>
          <div className="grid grid-cols-1 sm:grid-cols-3 gap-3">
            <KPI label="Total Billed"    loading={loading} value={formatCurrency(win.debit)}      icon={TrendingUp}   color="var(--color-accent-signature)" />
            <KPI label="Total Paid"      loading={loading} value={formatCurrency(win.credit)} sub={receivedNote || undefined}      icon={DollarSign}   color="#10b981" />
            <KPI label="Outstanding"     loading={loading} value={`${formatCurrency(Math.abs(win.closing))}${win.closing <= -0.005 ? ' Cr' : ''}`}  icon={Clock}        color="#ef4444" />
          </div>

          {/* Ledger Table */}
          <div className="bg-surface rounded-[14px] border border-line overflow-hidden print:overflow-visible print:rounded-none">
            <div className="px-4 pt-3.5 pb-3 border-b border-line flex items-center justify-between">
              <SectionHead title={`${selectedClient.name} — Ledger`} sub={loading ? 'Reading the account' : `${win.inRange.length} entries`} />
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
                {/* On paper this is a table with one cell, so its heading comes again on every page. */}
                <div className="min-w-[770px] print:min-w-0 print:table print:w-full">
                {/* Table header */}
                <div className="print:table-header-group print:break-inside-avoid">
                <div className={`${COLS} py-2 bg-tile border-b border-line`}>
                  {['Date','Type','Reference','Debit','Credit','Balance'].map(h => (
                    <span key={h} className="font-tight text-[12px] font-semibold text-mute">{h}</span>
                  ))}
                </div>
                </div>
                <div className="print:table-row-group">
                {ledgerRows.map((row, i) => {
                  const ts = TYPE_STYLE[row.type];
                  return (
                    // On paper the closing balance hangs on the last row, so it never stands alone on
                    // a page. Its words come from the style: the page itself has them once, below.
                    <div key={row.id} className="print:break-inside-avoid">
                    <div className={`${COLS} py-3.5 items-center border-b border-line print:break-inside-avoid hover:bg-tile/40 transition-colors`}>
                      <span className="text-xs font-semibold text-ink-2 tabular-nums">{row.date}</span>
                      <span className={`inline-flex px-2 py-0.5 rounded-full text-[12px] font-semibold w-fit ${ts.bg} ${ts.text}`}>{ts.label}</span>
                      <span className="text-xs font-semibold text-ink break-words tabular-nums">{row.description}</span>
                      <span className={`text-xs print:text-[10.5px] font-semibold tabular-nums ${row.debit > 0 ? 'text-bad-text' : 'text-body'}`}>
                        {row.debit > 0 ? formatCurrency(row.debit) : '—'}
                      </span>
                      <span className={`text-xs print:text-[10.5px] font-semibold tabular-nums ${row.credit > 0 ? 'text-good-text' : 'text-body'}`}>
                        {row.credit > 0 ? formatCurrency(row.credit) : '—'}
                      </span>
                      <span className={`text-xs print:text-[10.5px] print:whitespace-nowrap font-semibold tabular-nums ${{ ' Dr': 'text-bad-text', ' Cr': 'text-good-text' }[side(row.balance)] || 'text-body'}`}>
                        {formatCurrency(Math.abs(row.balance))}{side(row.balance)}
                      </span>
                    </div>
                    {i === ledgerRows.length - 1 && (
                      <div aria-hidden="true" data-paper-closing className="hidden print:flex justify-end gap-8 px-4 py-3.5 border-t border-line bg-tile/30">
                        <span data-t="Closing Balance" className="before:content-[attr(data-t)] text-[11.5px] font-semibold text-body uppercase tracking-[0.07em]" />
                        <span data-t={closing} className={`before:content-[attr(data-t)] text-sm font-semibold tabular-nums ${closingTone}`} />
                      </div>
                    )}
                    </div>
                  );
                })}
                </div>
                </div>
                </div>
                {/* Closing balance */}
                <div className="flex justify-end gap-8 px-4 py-3.5 print:hidden border-t border-line bg-tile/30">
                  <span className="text-[11.5px] font-semibold text-body uppercase tracking-[0.07em]">Closing Balance</span>
                  <span className={`text-sm font-semibold tabular-nums ${closingTone}`}>{closing}</span>
                </div>
              </div>
            )}
          </div>
        </>
      )}

      <StatementViewer open={viewing && statementRead} client={selectedClient} business={businessProfile || {}} rows={allRows}
        today={todayISOInAppTZ()} period={range} cur={businessProfile?.currencySymbol || '₹'} onClose={closeSheet} />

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
