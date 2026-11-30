/**
 * "Is there something on screen a reload would throw away?"
 *
 * Screens that hold work in component state say so here -- the POS cart while
 * it has items, the checkout step while it is open -- so the service-worker
 * update (lib/swUpdate.js) never reloads under them. Keyed, so two screens
 * cannot clear each other's flag.
 *
 *   useEffect(() => markUnsaved('pos-cart', cart.length > 0), [cart.length]);
 *   useEffect(() => () => markUnsaved('pos-cart', false), []);
 */
const flags = new Set();

export function markUnsaved(key, on) {
  if (!key) return;
  if (on) flags.add(key); else flags.delete(key);
}

export const hasUnsavedWork = () => flags.size > 0;

/** For tests. */
export const __resetUnsavedWork = () => flags.clear();
