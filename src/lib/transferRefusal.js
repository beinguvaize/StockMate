/**
 * What the user is told when the server refuses a stock transfer.
 * ==========================================================================
 *
 * `transfer_inventory_atomic` raises `MARKER: a readable sentence`, the same
 * shape `process_sale` uses for the credit limit and the negative-stock block.
 * The marker lets code tell a REFUSAL (the rule said no, and the transfer is
 * fixable by changing the number) from a FAILURE (something broke).
 *
 * The server's sentence is kept, never replaced. A transfer refused because
 * "Paper Cup 210 Ml has 359.00 at the source and this moves 1359.00" tells the
 * user exactly what to type instead; a generic "Transfer failed" makes them
 * guess. The marker itself is stripped because it is for code — a person
 * reading TRANSFER_SHORT on a screen has learned nothing and assumes the app
 * is broken.
 */

import { mayHaveCommitted, messageOf } from './serverReach';
import { classifyError } from './errorCodes';

/** Said when a busy server (a deadlock among them) refused a move whole. */
export const BUSY_MOVE = 'The server was busy, so this did not move. Try again. (SRV-02)';
/** The same, when an earlier try of this move was never confirmed. */
export const BUSY_RESEND = 'The server was busy. The first try is still not confirmed. (SRV-02)';
/** Nothing was sent this time, and an earlier try was never confirmed. */
export const STOPPED_RESEND = 'A stock place could not be read, so nothing was sent this time. The first try is still not confirmed.';
/** The same stop, for a line with no open try. */
export const STOPPED_MOVE = 'A stock place could not be read, so this did not move. Try again.';
export const isBusyRefusal = (error) => classifyError(error).code === 'SRV-02' && !mayHaveCommitted(error);

/** The server's own words, or '' for a gateway's HTML page (it stays in the console log). */
export const plainReason = (error) => {
  const raw = messageOf(error);
  return /<(!doctype|html|head|body|center|h1)\b/i.test(raw) ? '' : raw;
};

/** Every marker the function can raise, and the heading that goes with it. */
export const TRANSFER_MARKERS = [
  ['TRANSFER_SHORT', 'Not enough stock at the source'],
  ['TRANSFER_INVALID', 'That transfer cannot be made'],
];

/**
 * Turn a Postgres error into { title, detail, refused }.
 *
 * `refused: true` means the shop's own rule declined it and the form should
 * stay exactly as it is so the user can change one field and retry.
 * `unconfirmed: true` means no answer came: the goods may have moved. Sending the
 * same move again is safe (it carries the same id, 20270276).
 * Everything else (a missing function, an RLS denial) keeps its original text rather than
 * being dressed up as a stock problem, because the real reason is the only
 * thing that makes them fixable.
 */
export function describeTransferError(error) {
  const raw = plainReason(error);

  for (const [marker, title] of TRANSFER_MARKERS) {
    const at = raw.indexOf(`${marker}:`);
    if (at !== -1) {
      return { title, detail: raw.slice(at + marker.length + 1).trim(), refused: true };
    }
  }

  if (isBusyRefusal(error)) {
    return error.lostBefore
      ? { title: "Couldn't confirm this move", detail: BUSY_RESEND, refused: false, unconfirmed: true }
      : { title: 'Not moved', detail: BUSY_MOVE, refused: false, busy: true };
  }

  if (mayHaveCommitted(error)) {
    return { title: "Couldn't confirm this move", detail: raw || 'The server did not answer.', refused: false, unconfirmed: true };
  }

  // Not a refusal. Say so plainly and hand over the server's own words:
  // hiding why is how an outage looks like a user error.
  return { title: 'Transfer failed', detail: raw, refused: false };
}
