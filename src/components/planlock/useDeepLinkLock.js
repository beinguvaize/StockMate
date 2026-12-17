import { useEffect, useRef } from 'react';
import { usePlanLock } from '../../context/planLockState';

/**
 * A create form opened from a deep link (/purchases?new=1, ?reorder=,
 * /expenses?new=1) can open before the plan answer arrives. If the answer
 * then says "locked":
 *   - nothing typed yet: the form closes into the poster;
 *   - something typed: the form stays exactly as it is and the poster opens
 *     over it (its Save is refused at submit, so nothing is sent).
 * Typed work is never thrown away.
 *
 *   const dl = useDeepLinkLock({ open, fromLink, onClose });
 *   <div {...dl.touchProps} className="contents"><Form .../></div>
 *
 * touchProps listen for input/change in the capture phase; React events pass
 * through portals, so a form drawn in a dialog portal is still heard.
 */
export function useDeepLinkLock({ open, fromLink, onClose }) {
  const { locked, openPoster } = usePlanLock();
  const typed = useRef(false);
  const handled = useRef(false);

  useEffect(() => {
    if (!open) { typed.current = false; handled.current = false; }
  }, [open]);

  useEffect(() => {
    if (!open || !fromLink || !locked || handled.current) return;
    handled.current = true;
    if (!typed.current) onClose?.();
    openPoster();
  }, [open, fromLink, locked, onClose, openPoster]);

  const touch = () => { typed.current = true; };
  return { touchProps: { onInputCapture: touch, onChangeCapture: touch } };
}
