import { useLayoutEffect, useRef, useState } from 'react';

/**
 * Height that takes an element from where it starts down to the bottom of the
 * window, less the page's own bottom padding (so nothing touches the edge and
 * there is no empty band under it). Re-measured on resize and when anything
 * above it changes height (a banner, the tabs).
 *
 * Returns [ref, height]. height is null until measured, and on a narrow
 * screen (below `minWidth`) where the panes stack and the page scrolls.
 */
export function useFillHeight({ minWidth = 1024, minHeight = 520, gap = 10 } = {}) {
  const ref = useRef(null);
  const [height, setHeight] = useState(null);

  useLayoutEffect(() => {
    const el = ref.current;
    if (!el || typeof window === 'undefined') return undefined;
    let frame = 0;
    const measure = () => {
      cancelAnimationFrame(frame);
      frame = requestAnimationFrame(() => {
        if (!ref.current) return;
        if (window.innerWidth < minWidth) { setHeight(null); return; }
        const top = ref.current.getBoundingClientRect().top + window.scrollY;
        const main = ref.current.closest('main');
        const padBottom = main ? parseFloat(getComputedStyle(main).paddingBottom) || 0 : 0;
        const kiosk = main?.hasAttribute('data-kiosk');
        const h = Math.floor(window.innerHeight - top - padBottom - (kiosk ? 0 : gap));
        setHeight(Math.max(minHeight, h));
      });
    };
    measure();
    window.addEventListener('resize', measure);
    // Anything above it growing or shrinking moves its top.
    const ro = typeof ResizeObserver !== 'undefined' ? new ResizeObserver(measure) : null;
    const main = el.closest('main');
    // main itself too: entering or leaving full screen swaps the shell
    // (top bar outside main goes, padding changes) after the window resize
    // has already fired, so only main's own size change tells us top moved.
    if (ro && main) ro.observe(main);
    if (ro && main) Array.from(main.children).forEach((c) => { if (!c.contains(el)) ro.observe(c); });
    if (ro && el.parentElement) Array.from(el.parentElement.children).forEach((c) => { if (c !== el) ro.observe(c); });
    return () => { cancelAnimationFrame(frame); window.removeEventListener('resize', measure); ro?.disconnect(); };
  }, [minWidth, minHeight, gap]);

  return [ref, height];
}
