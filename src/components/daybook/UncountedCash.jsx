import React from 'react';
import { money } from './parts';
import { addUp } from '../../lib/dayBook';
import { cn } from '../../lib/utils';

/**
 * Cash in the drawer of what this close goes without (dayCloseQueue `cash`).
 * Counted, the close posts it as a difference and the bill or collection posts it
 * again when it arrives. What waits arrives on the closed day, so the next day has
 * to start with its cash; a refused one may never arrive, or be made again on
 * another day, so nothing is said about the next day.
 *
 * `counting`: shown where the cash is counted, which has no Send now of its own.
 */
export default function UncountedCash({ cash, cy, counting = false, className }) {
  if (!cash) return null;
  const { unclear, waiting, refused, of } = cash;
  return (
    <p className={cn('text-[12.5px] leading-[1.45] text-ink', className)}>
      {unclear ? <b className="font-semibold">{counting ? 'Cancel and press' : 'Press'} Send now before you count the cash.</b> : (
        <>
          <b className="font-semibold">Do not count the {money(addUp(waiting, refused), cy)} cash {of}.</b>
          {waiting > 0 && (refused > 0
            ? ` Add only ${money(waiting, cy)}, from what is waiting, to the next day's opening.`
            : " Add it to the next day's opening.")}
        </>
      )}
    </p>
  );
}
