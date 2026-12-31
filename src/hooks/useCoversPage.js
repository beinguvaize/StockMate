import { useEffect, useLayoutEffect, useRef } from 'react';

/**
 * An open dialog covers the page. Its scrim keeps the mouse off; this keeps off everything
 * else: all that is on the body when the dialog opens becomes `inert`, so Tab, a key or a
 * click reaches nothing behind it, whatever the page has there. Notices (data-over-dialogs)
 * stay in reach, and so does what is opened later, from the dialog itself.
 *
 * Keys a page listens for on the document are not stopped by `inert`: such a listener asks
 * pageCovered() (or dialogOpen(), which counts side panels too).
 */
const layers = new Set();
const counts = new WeakMap();   // element -> open dialogs that cover it

const cover = (own) => {
  const covered = [...document.body.children].filter((el) => el !== own && !el.contains?.(own) && !el.hasAttribute('data-over-dialogs'));
  for (const el of covered) {
    counts.set(el, (counts.get(el) || 0) + 1);
    el.setAttribute('inert', '');
  }
  const layer = {};
  layers.add(layer);
  return () => {
    if (!layers.delete(layer)) return;
    for (const el of covered) {
      const left = (counts.get(el) || 1) - 1;
      counts.set(el, left);
      if (!left) el.removeAttribute('inert');
    }
  };
};

export const pageCovered = () => layers.size > 0;
export const dialogOpen = () => pageCovered() || !!document.querySelector('[role="dialog"]');

/** `ref`: the dialog's outermost element, a child of the body. */
export function useCoversPage(ref, open) {
  const lift = useRef(null);
  // Covered after useDialogClose has noted where the focus was, lifted before it gives it back.
  useEffect(() => { if (open && ref.current) lift.current = cover(ref.current); }, [open, ref]);
  useLayoutEffect(() => () => { lift.current?.(); lift.current = null; }, [open]);
}
