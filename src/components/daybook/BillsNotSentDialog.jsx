import React from 'react';
import { RefreshCcw, Send } from 'lucide-react';
import Dialog from '../ui/Dialog';
import { Button } from '../ui/button';
import { Banner, Line, money } from './parts';
import { dayLabel } from '../../lib/dayBookView';

const nBills = (n) => `${n} bill${n === 1 ? '' : 's'}`;

/**
 * Asked before a day is closed while bills of it are still in this browser
 * (lib/dayCloseQueue). `found` null: the queue could not be read.
 * `tried`: Send now was pressed and these are still here.
 */
export default function BillsNotSentDialog({ date, cy, found, sending, tried, onSend, onWait, onCloseAnyway }) {
  const n = found?.ids.length || 0;
  const it = n === 1 ? 'it' : 'them';
  const row = (label, p) => p.count > 0 && (
    <Line label={`${nBills(p.count)} ${label}`} value={<>{money(p.total, cy)} <em className="font-sans text-[11px] font-medium not-italic text-mute">({money(p.taken, cy)} taken)</em></>} />
  );
  return (
    <Dialog open onClose={onWait} width={480} subtitle={dayLabel(date)}
      title={found ? `${nBills(n)} of this day ${n === 1 ? 'is' : 'are'} not on the server` : 'Could not check for waiting bills'}
      footer={(
        <>
          <Button variant="secondary" onClick={onWait}>Wait</Button>
          <Button variant="outline" disabled={sending} onClick={onCloseAnyway}>{found ? `Close without ${it}` : 'Close anyway'}</Button>
          <Button variant="dark" disabled={sending} onClick={onSend}>
            {sending ? <RefreshCcw className="animate-spin" /> : <Send />} {sending ? 'Sending…' : found ? 'Send now' : 'Check again'}
          </Button>
        </>
      )}>
      {found ? (
        <>
          {row('waiting to be sent', found.waiting)}
          {row('refused by the server', found.refused)}
          <Banner className="mt-3">
            <b className="font-semibold">If you close the day now, the closing will be without {it}.</b>{' '}
            {found.waiting.count > 0 && 'Waiting bills are normally sent by themselves in a few seconds when there is internet. '}
            {found.refused.count > 0 && 'A refused bill stays here until it is put right: the sync button at the top shows why.'}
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
