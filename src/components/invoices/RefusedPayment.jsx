import React from 'react';
import { Link } from 'react-router-dom';
import { Badge } from '../ui/badge';
import { formatCurrency, formatShortDateTime } from '../../lib/utils';

/** A payment kept on this device that the server did not record, or did not confirm (lib/refusedPayments). */
const word = (p) => (p.refused ? 'not recorded' : 'not confirmed');

export const RefusedPaymentBadge = ({ payments }) => (payments?.length
  ? <Badge tone="bad" title={payments[0].reason || undefined}>Payment {word(payments[0])}</Badge>
  : null);

export const RefusedPaymentBand = ({ payments, number, customer }) => (payments || []).map((p) => (
  <div key={p.opId} role="alert" className="m-rise mb-3.5 rounded-xl border border-line bg-bad-soft px-3.5 py-2.5 text-[13px] text-ink-2">
    <b className="block font-tight text-[14px] font-semibold text-bad-text">Payment of {formatCurrency(p.amount)} {word(p)}</b>
    <p className="mt-0.5">
      {p.refused ? 'The server refused it' : 'The server did not confirm it'}
      {p.reason ? <>: “{p.reason}”</> : '.'}
    </p>
    <p className="mt-0.5 text-body">
      {[number && `Invoice ${number}`, customer, p.takenAt && `taken on this device ${formatShortDateTime(p.takenAt)}`].filter(Boolean).join(' · ')}
    </p>
    <p className="mt-0.5 text-body">
      It is kept on this device and tried again at each sync.
      {p.refused ? ' Until it is recorded, the paid amount shown here can still include it.' : ' It may already be recorded: check before taking the money again.'}
      {' '}<Link to="/sync-diagnostics" className="font-tight font-semibold text-amber-text underline-offset-4 hover:underline">Sync Diagnostics</Link>
    </p>
  </div>
));
