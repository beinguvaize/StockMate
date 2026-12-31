/**
 * Waiting for a page under test without guessing how fast the machine is. The stand-in server
 * counts the reads it is answering (tracked); `calm` waits the time asked for, and on until none
 * is open and a few turns have passed without a new one. A fixed wait alone lets a slow machine go on
 * with what the page showed before.
 */
let open = 0;
export async function tracked(read) {
  open += 1;
  try { return await read(); } finally { open -= 1; }
}
/** turn: one short turn of the page, usually inside act(). */
export async function calm(turn, ms) {
  const from = Date.now();
  let still = 0;
  while (Date.now() - from < ms || (still < 8 && Date.now() - from < ms + 6000)) {
    await turn();
    still = open ? 0 : still + 1;
  }
}
/** After a page was taken away: its last answers come while there is still a window. */
export const rest = (ms = 60) => calm(() => new Promise((r) => { setTimeout(r, 4); }), ms);
/** The device's saved copy as on a new device: what one test stored is not the next one's. */
export async function emptyDevice() {
  await rest(0);
  await (await import('../lib/offline/cache.js')).clearAll();
}
