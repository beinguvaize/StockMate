import { useEffect } from 'react';
import { runProbe } from './probe';

/**
 * Renders nothing. After the page that holds it has rendered, hands the bill it
 * printed to the Rust core shadow (printShadow.shadowPrinted): fire and forget.
 * Off unless the demo shop and the browser flag; when off, nothing more is
 * loaded (not the shadow's code, not the core) and `build` is never called.
 * When on, `build(printShadow)` reads the page's own already-worked-out figures
 * through one of printShadow's builders.
 *
 * A page puts it inside its tree, after its figures are worked out, so the
 * figures compared are the very ones it shows, and its markup does not change.
 */
export default function ShadowProbe({ where, tenantId, billId = null, build }) {
  useEffect(() => { runProbe(where, tenantId, build, billId); });
  return null;
}
