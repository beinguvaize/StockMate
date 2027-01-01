import React from 'react';
import { useDialogClose } from '../../hooks/useDialogClose';
import { X, Printer, ChevronLeft, FileText } from 'lucide-react';
import { createPortal } from 'react-dom';
import { formatTime } from '../../lib/utils';
import { addUp } from '../../lib/dayBook';
import { methodLabel } from '../../lib/dayBookView';
import { Button } from '../ui/button';
import { Badge } from '../ui/badge';
import { Table, TableHeader, TableBody, TableRow, TableHead, TableCell } from '../ui/table';
import { Tile, Tiles } from '../daybook/parts';

const fmt = (n) => (Number(n) || 0).toLocaleString('en-IN', { minimumFractionDigits: 2, maximumFractionDigits: 2 });

// "Thursday, 26 November 2026" for a YYYY-MM-DD shop day.
const longDay = (s) => {
  const m = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(s || ''));
  if (!m) return '';
  return new Date(Date.UTC(+m[1], +m[2] - 1, +m[3]))
    .toLocaleDateString('en-IN', { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric', timeZone: 'UTC' });
};

/**
 * Daily Financial Ledger (mockup daybook-08): a paper sheet over the page.
 *
 * Every figure is the Day Book's own ledger (buildDayLedger), so the sheet
 * and the page cannot disagree. It used to recompute from the day's sales
 * and expenses alone and called every non-credit sale "cash" — bank/UPI
 * sales included — and ran its balance on full invoice totals, credit sales
 * too. Now: Cash In is only money that reached the drawer in cash; Bank/UPI
 * and credit are shown on their own lines and never move the balance.
 *
 * Rendered into document.body so printing can hide everything else
 * (index.css, `.print-sheet`): it used to carry `no-print` itself, so Print
 * hid the sheet and printed the page behind it.
 */
const DailyLedgerDetail = ({
  date,
  ledger,
  businessProfile = {},
  onClose
}) => {
  useDialogClose(onClose);
  const currency = businessProfile?.currencySymbol || '₹';
  const L = ledger || {};
  const openingBalance = Number(L.openingBal) || 0;
  const closingBalance = Number(L.closingBal) || 0;
  const isDeficit = closingBalance < 0;
  const entries = L.entries || [];
  const cashIn = Number(L.cashIn) || 0;
  const cashOut = Number(L.cashOut) || 0;
  const bankIn = Number(L.bankIn) || 0;
  const bankOut = Number(L.bankOut) || 0;
  const creditSales = Number(L.creditSales) || 0;
  const netCash = addUp(cashIn, -cashOut);
  const timeOf = (v) => {
    const t = new Date(v);
    return /T/.test(String(v || '')) && !isNaN(t.getTime()) ? formatTime(v) : '—';
  };

  const money = (n) => `${currency}${fmt(n)}`;

  const sheet = (
    <div className="print-sheet m-scrim fixed inset-0 z-[100] flex flex-col bg-frame" role="dialog" aria-modal="true" aria-label="Daily Financial Ledger">
      <div className="no-print flex shrink-0 items-center gap-2.5 border-b border-sep bg-surface px-[22px] py-3.5">
        <Button variant="outline" size="icon" aria-label="Back to the Day Book" onClick={onClose}><ChevronLeft /></Button>
        <b className="font-tight text-[16px] font-semibold">Daily Financial Ledger</b>
        <span className="flex-1" />
        <Button variant="dark" size="sm" onClick={() => window.print()}><Printer /> Print</Button>
        <Button variant="ghost" size="icon" aria-label="Close" onClick={onClose}><X /></Button>
      </div>

      <div className="print-sheet-scroll flex-1 overflow-y-auto px-4">
        <div className="m-dialog mx-auto my-[22px] w-full max-w-[860px] rounded-md bg-surface px-5 py-7 shadow-[0_1px_3px_rgba(17,20,24,0.12)] sm:px-10 sm:py-[34px]">
          <div className="mb-[18px] flex items-start justify-between border-b-2 border-ink pb-3.5">
            <div>
              <b className="font-tight text-[20px] font-semibold">{businessProfile?.name || 'Ledgr'}</b>
              <small className="mt-0.5 block text-[13px] text-body">Daily Financial Ledger · {date ? longDay(date) : 'Today'}</small>
            </div>
            <small className="text-[12.5px] text-mute">{entries.length} transactions</small>
          </div>

          <Tiles>
            <Tile label="Opening Cash" value={money(openingBalance)} />
            <Tile label="Cash In" tone="pos" value={money(cashIn)} sub={`bank / UPI in: ${money(bankIn)}`} />
            <Tile label="Cash Out" tone="neg" value={money(cashOut)} sub={`bank / UPI out: ${money(bankOut)}`} />
            <Tile label="Closing Cash" tone={isDeficit ? 'deficit' : 'dark'}
              value={`${isDeficit ? '−' : ''}${money(Math.abs(closingBalance))}`}
              sub={isDeficit ? 'Cash deficit' : 'Expected in drawer'} />
          </Tiles>

          <div className="mb-4 grid gap-x-8 gap-y-1 text-[13px] sm:grid-cols-2">
            {[
              ['Cash sales', L.cashSales],
              ['Cash collections', L.cashCollect],
              ['Bank / UPI sales', L.bankSales],
              ['Bank / UPI collections', L.bankCollect],
              ['Credit given (not received)', creditSales],
              ['Expenses (all methods)', L.totalExpenses],
              ['Purchase & supplier payments', L.totalPurchPaid],
              ...(Number(L.otherCashIn) > 0 ? [['Other cash in', L.otherCashIn]] : []),
              ...(Number(L.otherCashOut) > 0 ? [['Other cash out', L.otherCashOut]] : []),
              ...(Number(L.lateCash) ? [['Arrived after the close', L.lateCash]] : []),
              ...(Number(L.cashReversed) > 0 ? [['Collections reversed (cash)', L.cashReversed]] : []),
              ...(Number(L.bankReversed) > 0 ? [['Bank / UPI collections reversed', L.bankReversed]] : []),
            ].map(([label, v]) => (
              <div key={label} className="flex justify-between border-b border-sep py-1">
                <span className="text-body">{label}</span>
                <b className="font-tight font-semibold tabular-nums">{Number(v) < 0 ? '−' : ''}{money(Math.abs(Number(v) || 0))}</b>
              </div>
            ))}
          </div>

          <div className="mb-2.5 flex items-baseline gap-2.5">
            <h3 className="font-tight text-[15px] font-semibold">Transaction Log</h3>
            <span className="flex-1" />
            <small className={`text-[12.5px] font-semibold ${netCash >= 0 ? 'text-good-text' : 'text-bad-text'}`}>
              Net cash {netCash >= 0 ? '+' : '−'}{money(Math.abs(netCash))}
            </small>
          </div>
          <Table wrapperClassName="rounded-[14px] border border-line">
            <TableHeader className="[&_th]:bg-tile [&_th]:whitespace-nowrap">
              <tr>
                <TableHead>Time</TableHead>
                <TableHead>Activity</TableHead>
                <TableHead>Method</TableHead>
                <TableHead numeric>In (+)</TableHead>
                <TableHead numeric>Out (−)</TableHead>
                <TableHead numeric>Balance</TableHead>
              </tr>
            </TableHeader>
            <TableBody>
              {entries.map((tx, idx) => {
                const credit = tx.type === 'CREDIT_SALE';
                const income = tx.type === 'INCOME';
                return (
                  <TableRow key={tx.id || idx} className={tx.movesCash ? '' : '[&>td]:text-mute'}>
                    <TableCell className="whitespace-nowrap text-ink-2">{timeOf(tx.createdAt)}</TableCell>
                    <TableCell>
                      <b className="font-tight font-semibold">{tx.title}</b>
                      {tx.voided && <Badge tone="warn" className="ml-1.5">Voided</Badge>}
                      {!tx.movesCash && <small className="block text-[11.5px]">{credit ? 'Credit · not received' : 'Not cash · balance unchanged'}</small>}
                    </TableCell>
                    <TableCell className="text-body">{credit ? 'Credit' : methodLabel(tx.method)}</TableCell>
                    <TableCell numeric className="whitespace-nowrap">
                      {income ? <span className={tx.movesCash ? 'text-good-text' : ''}>+{money(tx.amount)}</span>
                        : credit ? <span className="text-faint">{money(tx.invoiceAmount ?? tx.amount)}</span>
                          : <span className="text-faint">—</span>}
                    </TableCell>
                    <TableCell numeric className="whitespace-nowrap">
                      {!income && !credit ? <span className={tx.movesCash ? 'text-bad-text' : ''}>−{money(tx.amount)}</span> : <span className="text-faint">—</span>}
                    </TableCell>
                    <TableCell numeric className={`whitespace-nowrap ${tx.runningBalance < 0 ? 'text-bad-text' : ''}`}>
                      {tx.runningBalance < 0 ? '−' : ''}{money(Math.abs(tx.runningBalance))}
                    </TableCell>
                  </TableRow>
                );
              })}
              {entries.length === 0 && (
                <tr>
                  <td colSpan={6} className="px-4 py-14 text-center">
                    <span className="mx-auto mb-3 grid h-12 w-12 place-items-center rounded-[14px] bg-tile text-mute"><FileText size={22} strokeWidth={1.8} /></span>
                    <span className="font-tight text-[11px] font-semibold uppercase tracking-[0.07em] text-mute">No transactions recorded</span>
                  </td>
                </tr>
              )}
            </TableBody>
          </Table>
          <p className="mt-3 text-[12.5px] text-body">
            {(L.sales || []).length} sales · {L.expenseCount || 0} expenses · {L.collectCount || 0} collections ·{' '}
            <span className={netCash >= 0 ? 'text-good-text' : 'text-bad-text'}>Net cash {netCash >= 0 ? '+' : '−'}{money(Math.abs(netCash))}</span>
          </p>

          <div className="mt-14 grid grid-cols-2 gap-[60px] text-center text-[12px] text-mute">
            <div><i className="mb-1.5 block border-t border-ink-2" />Manager Signature</div>
            <div><i className="mb-1.5 block border-t border-ink-2" />Auditor Signature</div>
          </div>
        </div>
      </div>
    </div>
  );
  return typeof document === 'undefined' ? sheet : createPortal(sheet, document.body);
};

export default DailyLedgerDetail;
