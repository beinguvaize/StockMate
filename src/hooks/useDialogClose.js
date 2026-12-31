import { useEffect, useInsertionEffect, useRef } from 'react';

/**
 * Standard dialog behaviour for hand-rolled overlays: Escape to close, body
 * scroll locked while open, focus returned to whatever opened it.
 *
 * None of the app's overlays did any of this — every modal could only be
 * dismissed with the mouse, which is a real cost in a keyboard-driven billing
 * flow. This is the small alternative to pulling in Radix for all of them.
 *
 * Nested dialogs are handled via a module-level stack: Escape only closes the
 * top-most one, and scroll unlocks only once the last one is gone.
 *
 *   const [open, setOpen] = useState(false);
 *   useDialogClose(() => setOpen(false), { enabled: open });
 *
 * For a component that only renders while open, `enabled` can be omitted:
 *   useDialogClose(onCancel);
 */
const stack = [];

// What had the focus, and everything around it: when the button itself is gone by then (the
// bill is paid, its Pay button with it), the nearest thing left that takes focus gets it.
const pathOf = (el) => { const path = []; for (let x = el; x && x !== document.body; x = x.parentElement) path.push(x); return path; };
const focusFirst = (path) => {
  for (const el of path) {
    if (el.isConnected === false || typeof el.focus !== 'function') continue;
    try { el.focus({ preventScroll: true }); } catch { continue; }
    if (document.activeElement === el) return;
  }
};
// One dialog in the place of another in the same moment: the new one gives the focus back.
let handed = null;

export function useDialogClose(onClose, options = {}) {
  const { enabled = true, closeOnEscape = true, lockScroll = true } = options;

  // Keep the latest callback without re-binding the listener every render.
  // Assigned in an effect, not during render — mutating a ref while rendering
  // is unsafe under concurrent rendering (and React's lint rules reject it).
  const onCloseRef = useRef(onClose);
  useEffect(() => { onCloseRef.current = onClose; });

  // Noted before the dialog's own field takes the focus (autoFocus comes later than this).
  const opener = useRef([]);
  useInsertionEffect(() => { if (enabled) opener.current = pathOf(document.activeElement); }, [enabled]);

  useEffect(() => {
    if (!enabled) return undefined;
    const path = handed || opener.current;
    handed = null;

    const token = {};
    stack.push(token);

    let prevOverflow;
    if (lockScroll && stack.length === 1) {
      prevOverflow = document.body.style.overflow;
      document.body.style.overflow = 'hidden';
    }

    const onKeyDown = (e) => {
      if (e.key !== 'Escape' || !closeOnEscape) return;
      if (stack[stack.length - 1] !== token) return; // only the top-most closes
      e.stopPropagation();
      onCloseRef.current?.();
    };
    document.addEventListener('keydown', onKeyDown);

    return () => {
      document.removeEventListener('keydown', onKeyDown);
      const i = stack.indexOf(token);
      if (i >= 0) stack.splice(i, 1);
      if (lockScroll && stack.length === 0) {
        document.body.style.overflow = prevOverflow ?? '';
      }
      // Send focus back where it came from, so tabbing resumes in place.
      const now = document.activeElement;
      if (now?.closest?.('[role="dialog"]') && now.isConnected && !path.includes(now)) {
        handed = path;
        setTimeout(() => { handed = null; }, 0);
        return;
      }
      focusFirst(path);
    };
  }, [enabled, closeOnEscape, lockScroll]);
}

export default useDialogClose;
