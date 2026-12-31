import React from 'react';
import { money } from './parts';
import { addUp } from '../../lib/dayBook';
import { cn } from '../../lib/utils';

/**
 * Cash in the drawer of what this close goes without (dayCloseQueue `cash`).
 * Counted, the close posts it as a difference and the bill or collection posts it
 * again when it arrives. What waits arrives on the closed day, so the next day has
 * to start with its cash. One path for what was refused: retried before the close,
 * or left out of the count and entered again the next day (both, and it is posted
 * twice). A refused change is posted on the bill's own day whenever it is made
 * again, so its cash goes with the next opening, as what waits.
 *
 * `counting`: shown where the cash is counted, which has no Send now of its own.
 */
export default function UncountedCash({ cash, cy, counting = false, className }) {
  if (!cash) return null;
  const { unclear, waiting, refused, count, changed, of } = cash;
  const again = refused > 0 || changed > 0;
  const [them, ones] = count > 1 ? ['them', 'the old ones'] : ['it', 'the old one'];
  return (
    <p className={cn('text-[12.5px] leading-[1.45] text-ink', className)}>
      {unclear ? <b className="font-semibold">{counting ? 'Cancel and press' : 'Press'} Send now before you count the cash.</b> : (
        <>
          {again && `Retry what was refused before you close. `}
          <b className="font-semibold">{again ? 'If you close now, do' : 'Do'} not count the {money(addUp(waiting, refused, changed), cy)} cash {of}.</b>
          {waiting > 0 && (again
            ? ` Add only ${money(waiting, cy)}, from what is waiting, to the next day's opening.`
            : " Add it to the next day's opening.")}
          {refused > 0 && ` The next day, enter ${waiting > 0 || changed > 0 ? 'what was refused' : them} again and do not retry ${ones}.`}
          {changed > 0 && ` If you make the refused change again, add its ${money(changed, cy)} to the next day's opening${waiting > 0 ? ' too' : ''}.`}
        </>
      )}
    </p>
  );
}
