import { createContext, useContext } from 'react';

/**
 * The plan-ended lock as screens read it. Kept apart from the provider
 * (PlanLockContext.jsx) so a screen that only asks "locked?" does not pull
 * in the plan read, auth and the poster.
 *
 * Outside the provider, and whenever the server says the shop is not locked,
 * this is OPEN: guard(fn) returns fn itself, so the screens behave and render
 * exactly as they did before the lock existed.
 */
export const OPEN = Object.freeze({
  locked: false,
  guard: (fn) => fn,
  openPoster: () => {},
  // At the moment of Save: true (and the poster opens) if the shop is locked
  // NOW, even when the form was opened before the answer arrived.
  blocked: () => false,
  // held(fn): the same write, or while locked { error: planEndedError() }
  // without calling it (for screens that show a write's { error }).
  held: (fn) => fn,
  lock: null,
});

export const PlanLockContext = createContext(OPEN);

export function usePlanLock() {
  return useContext(PlanLockContext);
}
