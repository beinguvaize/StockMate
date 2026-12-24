import { shadowEnabled } from './flag';
import { quietImport } from './quietLoad';

// ShadowProbe's effect. Loads printShadow (and through it the shadow and, on
// first use, the core) only when the switch is on.
const loadPrintShadow = () => quietImport('printShadow', () => import('./printShadow'));

/** The probe's effect, on its own for tests. Returns a promise of what the shadow did. */
export function runProbe(where, tenantId, build, billId = null, load = loadPrintShadow) {
  try {
    if (!shadowEnabled(tenantId)) return Promise.resolve({ status: 'off' });
    return Promise.resolve()
      .then(load)
      .then((ps) => ps.shadowPrinted(where, tenantId, () => build(ps), billId))
      .catch(() => ({ status: 'failed' })); // the shadow must never reach the page
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}
