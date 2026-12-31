import { shadowEnabled } from './flag';
import { quietImport } from './quietLoad';
import { countOutcome } from './counts';

// What the pages call. The check's own files are loaded only when the switch
// is on; when one is missing that is counted once, and the check stays off
// until the page is opened again.
const loadPrintShadow = () => quietImport('printShadow', () => import('./printShadow'));
const loadReturnShadow = () => quietImport('returnShadow', () => import('./returnShadow'));

const missing = new Set();

function run(where, file, tenantId, load, check) {
  try {
    if (missing.has(file) || !shadowEnabled(tenantId)) return Promise.resolve({ status: 'off' });
    return Promise.resolve()
      .then(load)
      .then(check, () => {
        if (missing.has(file)) return { status: 'off' };
        missing.add(file);
        countOutcome(where, 'failed');
        return { status: 'failed' };
      })
      .catch(() => ({ status: 'failed' })); // the shadow must never reach the page
  } catch {
    return Promise.resolve({ status: 'failed' });
  }
}

/** ShadowProbe's effect, on its own for tests. Returns a promise of what the shadow did. */
export const runProbe = (where, tenantId, build, billId = null, load = loadPrintShadow) =>
  run(where, 'printShadow', tenantId, load, (ps) => ps.shadowPrinted(where, tenantId, () => build(ps), billId));

/**
 * When a return is saved (useReturnRefunds): not waited for, changes and shows nothing.
 * `told`: { known, shown }, what the form knew of the bill and the refund it showed.
 */
export const runReturnCheck = (tenantId, sale, lines, taxMode, told = {}, load = loadReturnShadow) =>
  run('return', 'returnShadow', tenantId, load, (m) => m.shadowReturn(tenantId, sale, lines, taxMode, told));

/** Tests only: a new page. */
export const __resetProbeForTests = () => missing.clear();
