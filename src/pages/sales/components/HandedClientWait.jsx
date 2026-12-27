import React from 'react';
import { Button } from '../../../components/ui/button';

const WHY = {
  offline: 'This computer is offline and has no copy of this client.',
  unread: 'The server could not be reached, or did not answer in time.',
  missing: 'This client is not on your client list. They may have been removed.',
};

/**
 * Shown in place of a new bill while the client of its estimate or order is
 * looked up, and when they cannot be found (lib/useHandedClient).
 */
export default function HandedClientWait({ kind, why, onRetry, onWalkIn }) {
  const from = kind === 'order' ? 'this order' : kind === 'estimate' ? 'this estimate' : 'this bill';
  if (!why) {
    return <div role="status" className="m-rise rounded-xl border border-sep px-4 py-6 text-[13px] text-body">Finding the client of {from}…</div>;
  }
  return (
    <div role="alert" className="m-rise rounded-xl border border-sep px-4 py-5">
      <b className="block font-tight text-[14px] font-semibold text-ink">The client of {from} could not be found</b>
      <p className="mt-1 text-[13px] text-body">{WHY[why]} The items are kept. Try again, or open the bill as Walk-in; you can still choose a client on it.</p>
      <div className="mt-3 flex flex-wrap gap-2">
        <Button size="sm" onClick={onRetry}>Try again</Button>
        <Button size="sm" variant="secondary" onClick={onWalkIn}>Walk-in</Button>
      </div>
    </div>
  );
}
