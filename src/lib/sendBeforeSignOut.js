/**
 * Sends what is waiting before a stopped shop is signed out (desktop, AuthContext), under the queue's own lock:
 * an entry that is on its way must not be discarded meanwhile (lib/discardRefused). While another window holds the
 * lock this waits its turn. `limit` covers the wait and the sending; after it nothing new is started.
 */
import { pushOutbox, withSyncLock } from './offline/syncEngine';

const pause = (ms) => new Promise((done) => { setTimeout(done, ms); });

export async function sendBeforeSignOut({ limit = 20000, every = 250 } = {}) {
  let over = false;
  let timer;
  const inTurn = async () => {
    while (!over) {
      // null: someone else has the lock.
      const done = await withSyncLock(async () => ({ sent: over ? null : await pushOutbox() }));
      if (done) return done.sent;
      await pause(every);
    }
    return null;
  };
  try {
    return await Promise.race([
      inTurn(),
      new Promise((_, reject) => { timer = setTimeout(() => reject(new Error('send waiting changes timed out')), limit); }),
    ]);
  } finally {
    over = true;
    clearTimeout(timer);
  }
}
