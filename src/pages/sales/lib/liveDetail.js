/**
 * The bill the History panel shows: the one the person clicked, as the list
 * has it NOW. After a re-read (a reversal, a payment) the totals move with it;
 * if the bill is no longer in the list, the held copy is kept.
 */
export const liveDetail = (held, sales) => (held ? ((sales || []).find((s) => s.id === held.id) || held) : null);
