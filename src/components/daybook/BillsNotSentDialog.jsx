import React from 'react';
import { RefreshCcw, Send } from 'lucide-react';
import Dialog from '../ui/Dialog';
import { Button } from '../ui/button';
import { Banner, money } from './parts';
import { dayLabel } from '../../lib/dayBookView';

const nBills = (n) => `${n} bill${n === 1 ? '' : 's'}`;

/**
 * Asked before a day is closed while bills of it are still in this browser
 * (lib/dayCloseQueue). `found` null: the queue could not be read.
 * `tried`: Send now was pressed and these are still here.
 */
export default function BillsNotSentDialog({ date, cy, found, sending, tried, onSend, onWait, onCloseAnyway }) {
  const n = found?.ids.length || 0;
  const row = (label, p) => p.count > 0 && (
    // A long amount goes under its label on a narrow screen; no amount is split.
    <div className="flex flex-wrap justify-between gap-x-3 py-[3px] text-[13px] text-body">
      <span>{nBills(p.count)} {label}</span>
      <b className="ml-auto text-right font-tight text-[13.5px] font-semibold tabular-nums text-ink">
        <span className="whitespace-nowrap">{money(p.total, cy)}</span>{' '}
        <em className="whitespace-nowrap font-sans text-[11px] font-medium not-italic text-mute">({money(p.taken, cy)} taken)</em>
      </b>
    </div>
  );
  return (
    <Dialog open onClose={onWait} width={480} subtitle={dayLabel(date)}
      title={found ? `${nBills(n)} ${n === 1 ? 'has' : 'have'} not reached the server` : 'Could not check for waiting bills'}
      footer={(
        <div className="flex flex-wrap gap-2 [&>*]:flex-1">
          <Button variant="secondary" onClick={onWait}>Wait</Button>
          <Button variant="outline" disabled={sending} onClick={onCloseAnyway}>Close anyway</Button>
          <Button variant="dark" disabled={sending} onClick={onSend}>
            {sending ? <RefreshCcw className="animate-spin" /> : <Send />} {sending ? 'Sending…' : found ? 'Send now' : 'Check again'}
          </Button>
        </div>
      )}>
      {found ? (
        <>
          {row('waiting', found.waiting)}
          {row('refused', found.refused)}
          <Banner className="mt-3">
            <b className="font-semibold">If you close now, {n === 1 ? 'this bill is' : 'these bills are'} left out.</b>{' '}
            {found.waiting.count > 0 && 'Waiting bills go by themselves when there is internet. '}
            {found.refused.count > 0 && 'To see why a bill was refused, press the sync button at the top.'}
          </Banner>
          {tried && !sending && <p role="status" className="mt-2.5 text-[12.5px] text-bad-text">Tried to send. {nBills(n)} still could not go.</p>}
        </>
      ) : (
        <Banner>
          <b className="font-semibold">The bills kept in this browser could not be read.</b>{' '}
          If any of this day are still waiting, the closing will be without them.
        </Banner>
      )}
    </Dialog>
  );
}
