/**
 * The one update watcher for this page, shared by main.jsx (which starts it
 * with the service-worker container) and App.jsx (which tells it about screen
 * changes). See lib/swUpdate.js.
 */
import { createSwUpdater } from './swUpdate';

let instance = null;

export const swUpdater = {
  configure(deps) {
    if (instance) return instance;
    instance = createSwUpdater(deps);
    instance.start();
    return instance;
  },
  routeChanged() { instance?.routeChanged(); },
};
