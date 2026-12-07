/**
 * The app's one shared read store (lib/tableStore.js), wired to the real
 * device cache, write counter and probe. Hooks reach it through
 * offline/hookAdapter.readCacheThenRevalidate; screens through
 * hooks/useFreshness.js.
 */
import { createTableStore } from './tableStore.js';
import { createReadCache } from './readCache.js';
import { createProbeBatcher } from './syncProbe.js';
import { writeEpoch } from './writeEpoch.js';
import { readCacheEnabled } from './offline/mode.js';

const hasIdb = typeof indexedDB !== 'undefined';

/** The probe batcher, shared with salesStore so one focus is one probe call. */
export const sharedProbe = createProbeBatcher();

export const readStore = createTableStore({
  device: hasIdb ? createReadCache() : null,
  deviceOn: readCacheEnabled,
  epoch: writeEpoch,
  probe: sharedProbe,
});

/**
 * Called during render by TenantContext (idempotent): the store answers only
 * for this user and this shop. Children read before parents' effects run, so
 * an effect would be too late for the first screen.
 */
export const syncReadScope = (userId, tenantId) => readStore.setScope({ userId, tenantId });

/** Sign-out: drop memory and every saved copy on this device. */
export const clearReadStore = () => readStore.clearAll();
