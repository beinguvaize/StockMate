/**
 * The device's copy never replaces rows the server has already given.
 *
 * On a local-first install a screen reads the device's copy, shows it, and the
 * server's rows replace it a moment later (offline/hookAdapter
 * readCacheThenRevalidate). A screen reads several lists together and shows the
 * copies once ALL of them are in, so when one is slow the server can answer
 * first, and the old copy then went on screen over the newer rows and stayed
 * until the next refresh.
 *
 * One guard per screen. Each load starts with `begin()`; `server` wraps what
 * shows a server answer, `copy` what shows the copy. The copy is dropped when
 * the server answered for that list after this load began, whichever load it
 * answered. A bill still waiting to be sent is in the server's rows already
 * (hookAdapter adds it), so nothing of this device's own is lost.
 *
 * Local-first installs only: elsewhere what a read returns IS the server's
 * answer, and it is always shown.
 */
import { localFirstEnabled } from './offline/mode.js';

export function createLateCopyGuard({ enabled = localFirstEnabled } = {}) {
  const answers = new Map();      // list -> how many server answers were shown
  return {
    begin() {
      const before = new Map(answers);
      return {
        server: (list, show) => (rows) => {
          answers.set(list, (answers.get(list) || 0) + 1);
          show(rows);
        },
        /** @returns {boolean} false when the copy came too late and was dropped */
        copy: (list, show) => (rows) => {
          if (enabled() && answers.get(list) !== before.get(list)) return false;
          show(rows);
          return true;
        },
      };
    },
  };
}
