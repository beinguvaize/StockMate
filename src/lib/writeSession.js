/**
 * One id per opened form, one write at a time.
 * ==========================================================================
 *
 * A money form (Return items, Pay back credit) makes its id when it OPENS,
 * not when the button is pressed. The server records an id once (the return's
 * replay guard; refund_client_credit's processed_ops), so:
 *   · a double click sends once (the second press finds a write in flight);
 *   · a retry after a refusal, or after a dropped connection, resends the
 *     SAME id: if the first one had landed, the server answers with it and
 *     nothing is paid twice;
 *   · only closing the form and opening it again makes a new id.
 *
 * Pure (no React): the hooks keep one in a ref.
 *
 *   const s = writeSession(() => generateRef('CRN'));
 *   s.open();                          // makes the id
 *   const out = await s.submit((id) => send(id), classify);
 *   out.kind: 'done' | 'busy' | 'closed' | <classify(error).kind>
 */
export function writeSession(makeId) {
  let id = null;
  let inFlight = false;
  return {
    get id() { return id; },
    get busy() { return inFlight; },
    open() { id = makeId(); inFlight = false; return id; },
    close() { id = null; },
    /**
     * Send once with this form's id. `send(id)` resolves to { error } or a
     * result; a thrown error counts as a failure. `classify(error)` sorts a
     * failure (lib/clientRefund refundFailure). The id is kept on failure.
     */
    async submit(send, classify) {
      if (!id) return { kind: 'closed' };
      if (inFlight) return { kind: 'busy' };
      inFlight = true;
      const sentId = id;
      try {
        const res = await send(sentId);
        if (res?.error || res?.success === false) {
          const err = res.error || new Error('The server gave no reason.');
          return { ...classify(err), error: err, id: sentId };
        }
        return { kind: 'done', id: sentId, result: res };
      } catch (err) {
        return { ...classify(err), error: err, id: sentId };
      } finally {
        inFlight = false;
      }
    },
  };
}
