import React from 'react';
import { money } from './parts';
import { addUp } from '../../lib/dayBook';
import { cn } from '../../lib/utils';

/**
 * Cash in the drawer of what this close goes without (dayCloseQueue `cash`).
 * Counted, the close posts it as a difference and the bill or collection posts it
 * again when it arrives. It arrives on its own day, which is closed by then, so the
 * next day has to start with its cash. What was refused is no different: every sync
 * sends it again by itself. So nobody may be told to enter it a second time: both
 * would be saved.
 *
 * `counting`: shown where the cash is counted, which has no Send now of its own.
 */
export default function UncountedCash({ cash, cy, counting = false, className }) {
  if (!cash) return null;
  const { unclear, waiting, refused, changed, of } = cash;
  const again = refused > 0 || changed > 0;
  return (
    <p className={cn('text-[12.5px] leading-[1.45] text-ink', className)}>
      {unclear ? <b className="font-semibold">{counting ? 'Cancel and press' : 'Press'} Send now before you count the cash.</b> : (
        <>
          {again && `Retry what was refused before you close. `}
          <b className="font-semibold">{again ? 'If you close now, do' : 'Do'} not count the {money(addUp(waiting, refused, changed), cy)} cash {of}.</b>
          {" Add it to the next day's opening."}
          {again && ' What was refused is sent again by itself.'}
        </>
      )}
    </p>
  );
}
