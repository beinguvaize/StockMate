/**
 * The one update watcher for this page, shared by main.jsx (which starts it
 * with the service-worker container) and App.jsx (which tells it about screen
 * changes) and components/UpdateNotice.jsx (the "new version is ready"
 * notice). See lib/swUpdate.js. Before configure() -- and always in the
 * desktop app, where it is never started -- it reports "not stale".
 */
import { createSwUpdater } from './swUpdate';

let instance = null;
const IDLE = Object.freeze({ stale: false, dismissed: false });

export const swUpdater = {
  configure(deps) {
    if (instance) return instance;
    instance = createSwUpdater(deps);
    instance.start();
    return instance;
  },
  routeChanged() { instance?.routeChanged(); },
  subscribe(fn) { return instance ? instance.subscribe(fn) : () => {}; },
  getState() { return instance ? instance.getState() : IDLE; },
  requestReload(opts) { return instance ? instance.requestReload(opts) : 'none'; },
  dismiss() { instance?.dismiss(); },
};

