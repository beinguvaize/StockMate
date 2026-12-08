import React from 'react';
import { Check, CloudOff, Printer } from 'lucide-react';
import { Button } from '../../../../components/ui/button';
import { formatCurrency, formatShortDateTime, refTail, cn } from '../../../../lib/utils';
import Kbd from './Kbd';

const LABEL = { CASH: 'cash', UPI: 'UPI', BANK: 'bank', CARD: 'card', CREDIT: 'cash' };

/**
 * Left pane after a save: no full-screen receipt. Print (Ctrl+P) or the next
 * bill (Enter, or simply the next scan). The old "collect outstanding" pop-up
 * is one quiet row here. Offline it says plainly the bill is on this computer
 * and goes to the server by itself.
 */
export default function SavedPane({ saved, onPrint, onNewSale, onMakeInvoice, onOpenHistory, onCollect, canCollect }) {
  if (!saved) return null;
  const offline = saved.offline;
  const onAccount = Math.max(0, saved.total - saved.paid);
  return (
    <section className="flex flex-col items-center justify-center min-h-0 h-full overflow-y-auto py-6" aria-label="Bill saved" data-testid="pos-saved">
      <div className="w-full max-w-[520px] flex flex-col items-center gap-3 text-center px-2">
        <span className={cn('grid place-items-center w-16 h-16 rounded-full', offline ? 'bg-amber-soft text-amber-text' : 'bg-[#E6F6EC] text-[#12803b]')}>
          {offline ? <CloudOff size={28} /> : <Check size={30} strokeWidth={2.4} />}
        </span>
        <h2 className="font-tight text-[26px] font-semibold tracking-[-0.02em] text-ink" data-testid="pos-saved-title">
          {offline ? 'Bill saved on this computer' : 'Bill saved'}
        </h2>
        <div className="flex flex-col items-center gap-1.5 text-[12.5px] text-mute">
          {offline && <span className="font-tight font-semibold rounded-pill px-2.5 py-0.5 bg-amber-soft text-amber-text">Sends when the internet is back</span>}
          <span className="tabular-nums">{saved.billNo || refTail(saved.id)} · {formatShortDateTime(saved.at)}</span>
        </div>

        <div className="w-full rounded-[14px] bg-tile px-4 py-3 text-left text-[13.5px]" data-testid="pos-saved-summary">
          <div className="flex justify-between py-[5px] text-body"><span>Bill</span><b className="font-tight font-semibold text-ink tabular-nums">{formatCurrency(saved.total)}</b></div>
          <div className="flex justify-between py-[5px] text-body border-t border-line">
            <span>Collected now{saved.paid > 0 ? `, ${LABEL[saved.method] || 'cash'}` : ''}</span>
            <b className="font-tight font-semibold text-ink tabular-nums">{formatCurrency(saved.paid)}</b>
          </div>
          {onAccount > 0.004 && (
            <div className="flex justify-between py-[5px] text-body border-t border-line">
              <span>{saved.clientName ? `On ${saved.clientName}'s account` : 'Still to collect'}</span>
              <b className="font-tight font-semibold text-ink tabular-nums">{formatCurrency(onAccount)}</b>
            </div>
          )}
          {saved.change > 0.004 && (
            <div className="flex justify-between py-[5px] text-body border-t border-line">
              <span>Change to return</span>
              <b className="font-tight font-semibold text-ink tabular-nums">{formatCurrency(saved.change)}</b>
            </div>
          )}
        </div>

        {offline && (
          <p className="text-[12.5px] text-body max-w-[440px]">
            Stock on this computer is already updated. Nothing to do: it goes to the server by itself. The top bar shows it waiting.
          </p>
        )}

        <div className="flex gap-2.5 w-full">
          <Button variant="dark" className="flex-1 !h-[50px] !rounded-[14px] !text-[15px]" onClick={onPrint} aria-keyshortcuts="Control+P" data-testid="pos-print">
            <Printer /> Print receipt <Kbd onDark>Ctrl P</Kbd>
          </Button>
          <Button className="flex-1 !h-[50px] !rounded-[14px] !text-[15px]" onClick={onNewSale} aria-keyshortcuts="Enter" data-testid="pos-new-sale">
            New sale <Kbd onDark>Enter</Kbd>
          </Button>
        </div>
        <div className="flex gap-5">
          {onMakeInvoice && (
            <button type="button" onClick={onMakeInvoice} className="font-tight text-[13px] font-semibold text-amber-text hover:underline">Make GST invoice</button>
          )}
          {onOpenHistory && (
            <button type="button" onClick={onOpenHistory} className="font-tight text-[13px] font-semibold text-amber-text hover:underline">Open in History</button>
          )}
        </div>

        {canCollect && saved.prompt && (
          <div className="w-full flex items-center gap-3 text-left rounded-[14px] border border-line px-3.5 py-3 mt-1.5" data-testid="pos-collect-row">
            <div className="flex-1 min-w-0">
              {saved.prompt.excess > 0 ? (
                <>
                  <b className="block font-tight text-[13.5px] font-semibold text-ink tabular-nums">{formatCurrency(saved.prompt.excess)} paid over the bill</b>
                  <small className="text-[12px] text-mute">Put it against {saved.prompt.clientName}&apos;s older dues, or it was change?</small>
                </>
              ) : (
                <>
                  <b className="block font-tight text-[13.5px] font-semibold text-ink tabular-nums">{saved.prompt.clientName} now owes {formatCurrency(saved.prompt.owesNow)}</b>
                  <small className="text-[12px] text-mute">Take some of the older dues now?</small>
                </>
              )}
            </div>
            <Button variant="secondary" size="sm" onClick={onCollect}>{saved.prompt.excess > 0 ? 'Choose' : 'Collect payment'}</Button>
          </div>
        )}
      </div>
    </section>
  );
}
