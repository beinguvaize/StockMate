/**
 * A counter that moves on every write this tab sends to the server.
 *
 * The shared read store (lib/tableStore.js) reuses rows a screen already read
 * only while nothing has been written since they were read. A sale changes
 * stock, a payment changes a balance: after ANY save in this tab, the next
 * screen to open reads from the server again, exactly as before this existed.
 *
 * Bumped by lib/supabase.js for every request requestShare classifies as a
 * write (before it is sent and again when it answers, so a read that started
 * during a save is never taken as current).
 */
let epoch = 0;

export const writeEpoch = () => epoch;
export const bumpWriteEpoch = () => { epoch += 1; return epoch; };
/** Tests only. */
export const resetWriteEpoch = () => { epoch = 0; };
