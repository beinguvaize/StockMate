/**
 * Cash return and refund: the screen rules (approved mockup
 * mockups/cash-refund/cash-refund.html, Web 1-6 and the notes panel).
 * ==========================================================================
 *
 * Money logic stays on the server (20270186-89). Nothing here decides what
 * may be paid back: the most is client_refund_limit's figure, shown as it
 * comes; the amount typed is only compared with it so the screen can say
 * "Only ₹X can go back" before sending. The server is still the judge and
 * its refusal is shown in its own words.
 *
 * Pure: no React, no network. The phone mirrors these rules (see the PR).
 */
import { money } from './clientView';
import { mayHaveCommitted } from './serverReach';
import { isBillWaitingError } from './returnWaitsForBill';

/** Cash, UPI or Bank only (no cheque, no card), in the boards' order. */
export const REFUND_METHODS = Object.freeze([['CASH', 'Cash'], ['BANK', 'Bank'], ['UPI', 'UPI']]);
const METHOD_CODES = REFUND_METHODS.map(([c]) => c);

/** "Cash", "Bank", "UPI" for a refund method code. */
export const refundMethodLabel = (m) => {
  const c = String(m || '').toUpperCase();
  return (REFUND_METHODS.find(([k]) => k === c) || [null, c ? c.charAt(0) + c.slice(1).toLowerCase() : 'Cash'])[1];
};

/** "in cash", "by UPI", "by bank": how a method reads inside a sentence. */
export const refundMethodPhrase = (m) => {
  const c = String(m || '').toUpperCase();
  if (c === 'UPI') return 'by UPI';
  if (c === 'BANK') return 'by bank';
  return 'in cash';
};

/**
 * Where "Paid with" starts on a walk-in return: how the bill was paid, when
 * that is one of the three. Anything else (card, credit, a split) starts on
 * Cash; the person at the counter changes it.
 */
export function startingMethod(sale) {
  const m = String(sale?.paymentMethod ?? sale?.payment_method ?? '').toUpperCase();
  if (METHOD_CODES.includes(m)) return m;
  if (['NEFT', 'RTGS', 'TRANSFER', 'BANK_TRANSFER'].includes(m)) return 'BANK';
  return 'CASH';
}

const r2 = (n) => Math.round((Number(n) || 0) * 100) / 100;

/** The amount box as a number; NaN when it is empty or not a number. */
export const amountOf = (v) => {
  if (v === '' || v == null) return NaN;
  const n = Number(v);
  return Number.isFinite(n) ? r2(n) : NaN;
};

/**
 * The amount line's problem, or '' when it can be sent.
 *   limit  the most that can go back (server figure), or null when unknown
 *   held   the word the boards use for the pay-back dialog ("is held")
 */
export function refundAmountProblem(amount, limit, cur = '₹', { kind = 'return' } = {}) {
  const a = amountOf(amount);
  if (!Number.isFinite(a) || a <= 0) {
    return kind === 'return'
      ? 'Enter an amount above zero, or choose Keep as credit.'
      : 'Enter an amount above zero.';
  }
  if (limit != null && a > r2(limit) + 0.004) {
    return kind === 'return'
      ? `Only ${money(limit, cur)} can go back. Lower the amount.`
      : `Only ${money(limit, cur, { paise: 'always' })} is held.`;
  }
  return '';
}

/** True when the amount is above the most (the red ring and "Use ₹X"). */
export const overLimit = (amount, limit) => {
  const a = amountOf(amount);
  return limit != null && Number.isFinite(a) && a > r2(limit) + 0.004;
};

/**
 * Bills of this client still owing, display only: the return's own bill
 * first (when not fully paid), then the others, oldest first. Names come
 * from `billName(sale)`.
 */
export function owingBillNames({ sale, sales = [], clientId, billName }) {
  if (!clientId) return [];
  const owes = (s) => !s.voided_at && !s.deleted_at
    && (Number(s.totalAmount) || 0) - (Number(s.paidAmount) || 0) > 0.004;
  const mine = (sales || []).filter((s) => String(s.shopId ?? s.clientId ?? '') === String(clientId) && owes(s));
  const own = sale && mine.find((s) => s.id === sale.id);
  const others = mine.filter((s) => !sale || s.id !== sale.id)
    .sort((a, b) => String(a.date || a.created_at || '').localeCompare(String(b.date || b.created_at || '')));
  return [...(own ? [own] : []), ...others].map(billName);
}

/**
 * The short breakdown under the amount (Web 1, Phone 2, Phone 6). Every
 * figure comes from the return value, the server's limit and the amount:
 *   cleared = what the return clears first = value - limit
 *   rest    = what stays as credit        = limit - amount
 *
 * Returns the lines to draw: [{ key, label, amount, tone }] where tone is
 * 'plain' | 'mute' (the cleared line, shown as minus) | 'out' (money out).
 */
export function refundBreakdown({ value, limit, amount, method, owingOn = [] }) {
  const v = r2(value);
  const lim = r2(limit);
  const a = Math.max(0, Math.min(amountOf(amount) || 0, lim));
  const cleared = r2(Math.max(0, v - lim));
  const rest = r2(Math.max(0, lim - a));
  const on = owingOn.length === 1 ? ` on ${owingOn[0]}`
    : owingOn.length > 1 ? ` on ${owingOn.slice(0, 2).join(' and ')}${owingOn.length > 2 ? ' and others' : ''}`
    : '';
  const lines = [{ key: 'value', label: 'This return', amount: v, tone: 'plain' }];
  if (cleared > 0) lines.push({ key: 'cleared', label: `First clears what they still owe${on}`, amount: -cleared, tone: 'mute' });
  lines.push({ key: 'back', label: `Paid back now ${refundMethodPhrase(method)}`, amount: r2(a), tone: 'out' });
  if (rest > 0) lines.push({ key: 'rest', label: 'Stays as credit on their account', amount: rest, tone: 'plain' });
  return lines;
}

/** The fine print beside the buttons when money goes back. */
export function refundFinePrint({ limit, amount }) {
  const a = amountOf(amount);
  if (Number.isFinite(a) && Math.abs(a - r2(limit)) < 0.005) {
    return 'Nothing stays as credit. Lower the amount and the rest stays on their account.';
  }
  return '';
}

/**
 * What the return dialog's settle section shows for a named client.
 *
 *   online      false when the browser says it is offline
 *   canRefund   can_refund() (null while it is being asked)
 *   limit       client_refund_limit for this return value (null = unknown)
 *   limitError  why the limit could not be read
 *   value       this return's value
 *   salePaid    what was paid on the bill (display only)
 *
 * mode:
 *   'nothing'   no value yet: the section waits
 *   'checking'  asking the server for the most
 *   'credit'    only Keep as credit, with `reason` (offline, no right, limit failed)
 *   'owes'      the most is 0: one fixed result "Take it off what they owe"
 *   'choice'    both cards
 */
export function settleState({ online = true, canRefund = null, limit = null, limitError = null, loading = false, value = 0, salePaid = null }) {
  if (!(r2(value) > 0)) return { mode: 'nothing' };
  if (!online) {
    return { mode: 'credit', reason: 'Giving money back needs a connection. Keep as credit works as usual; pay back later from their account.' };
  }
  if (canRefund === false) {
    return { mode: 'credit', reason: 'Only the owner, or a login allowed to edit Sales, can give money back. The return stays as credit.' };
  }
  if (limitError) {
    return { mode: 'credit', reason: `Could not check how much can go back, so giving money back is off for now. (${limitError})`, retry: true };
  }
  if (loading || limit == null || canRefund == null) return { mode: 'checking' };
  if (r2(limit) <= 0) {
    const unpaid = salePaid != null && r2(salePaid) <= 0;
    return {
      mode: 'owes',
      reason: unpaid
        ? 'No money to give back: this bill has not been paid yet.'
        : 'No money to give back: they still owe more than this return.',
    };
  }
  return { mode: 'choice' };
}

/**
 * The submit button's words (Web 1, Web 6).
 *   giveBack  "Give money back now" (or a walk-in)
 */
export function returnButtonLabel({ busy, value, giveBack, amount, cur = '₹' }) {
  if (busy) return 'Processing';
  if (giveBack) {
    const a = amountOf(amount);
    return Number.isFinite(a) && a > 0 ? `Process return and pay ${money(a, cur)}` : 'Process return and pay';
  }
  return `Process return${r2(value) > 0 ? ` · ${money(value, cur)}` : ''}`;
}

// ── Errors ────────────────────────────────────────────────────────────────

/** Every HINT code the refund functions raise. */
export const REFUND_HINTS = Object.freeze([
  'REFUND_OVER_CREDIT', 'REFUND_OVER_RETURN', 'WALKIN_REFUND_IS_FULL', 'WALKIN_NEEDS_RETURN',
  'REFUND_METHOD', 'REFUND_AMOUNT', 'REFUND_ACCOUNT', 'REFUND_NOT_ALLOWED', 'REFUND_DELETE_OWNER_ONLY',
  'REFUND_NOT_FOUND', 'REFUND_CLIENT_NOT_FOUND', 'REFUND_CLIENT_MISMATCH', 'RETURN_NOT_FOUND',
  'RETURN_HAS_REFUND', 'REFUND_NO_ID',
]);

/** The HINT code on an error, from restRpc (err.hint) or supabase-js ({ hint }). */
export const hintOf = (err) => {
  const h = err && typeof err === 'object' ? (err.hint || err.details?.hint) : null;
  return typeof h === 'string' && h ? h.trim() : null;
};

/**
 * One failure, sorted for the screen:
 *   kind 'unconfirmed'  the connection dropped: it may have gone through.
 *                       Keep the form, offer a re-read; never "Not saved".
 *   kind 'hasRefund'    RETURN_HAS_REFUND: the Web 5 dialog
 *   kind 'overLimit'    REFUND_OVER_CREDIT / REFUND_OVER_RETURN: the inline
 *                       over-limit line, in the server's words
 *   kind 'billWaiting'  the return's bill is still in this device's outbox
 *                       (not sent), or the server refused it for a bill it
 *                       does not have yet: plain words, nothing was written
 *                       (lib/returnWaitsForBill)
 *   kind 'refused'      anything else the server refused: its own message
 * `message` is always the server's (or the browser's) own words, except for
 * 'billWaiting', whose raw database text is kept on err.cause and logged.
 */
export function refundFailure(err) {
  const raw = err && typeof err === 'object' ? err.message : err;
  const message = String(raw || '').trim() || 'The server refused it and gave no reason.';
  // Before the transport check: offline, every error reads as "may have gone
  // through", and this one provably did not.
  if (isBillWaitingError(err)) return { kind: 'billWaiting', hint: null, message };
  if (mayHaveCommitted(err)) return { kind: 'unconfirmed', hint: null, message };
  const hint = hintOf(err);
  if (hint === 'RETURN_HAS_REFUND') return { kind: 'hasRefund', hint, message };
  if (hint === 'REFUND_OVER_CREDIT' || hint === 'REFUND_OVER_RETURN') return { kind: 'overLimit', hint, message };
  return { kind: 'refused', hint, message };
}

// ── Ids: once per opened form ────────────────────────────────────────────

/** The refund made with a return: the server names it 'RFD-' || return id. */
export const refundIdForReturn = (returnId) => (returnId ? `RFD-${returnId}` : null);

// ── Words around a recorded refund ───────────────────────────────────────

/** "Refund paid ₹1,500 · Cash" (statement row, slip, menus). */
export const refundTitle = (r, cur = '₹') => `Refund paid ${money(r?.amount, cur)} · ${refundMethodLabel(r?.method)}`;

/** The toast after a refund: "₹1,500 in cash to Lakshmi Bakery." */
export const refundToastText = ({ amount, method, name }, cur = '₹') =>
  `${money(amount, cur)} ${refundMethodPhrase(method)} to ${name || 'the customer'}.`;

/**
 * After a return: what to say when the server's value for it is not the form's.
 * '' when they agree. `booked` null: the value could not be read back.
 */
export function returnValueNote(shown, booked, cur = '₹') {
  if (booked == null || !Number.isFinite(Number(booked))) return 'The value of the return could not be read back: check it in the Returns list.';
  if (Math.abs(Number(booked) - (Number(shown) || 0)) < 0.005) return '';
  return `The return was booked at ${money(booked, cur)}, not the ${money(shown, cur)} on the form.`;
}

/** Pay back credit: the "Advance after this" line. */
export function advanceAfter(held, amount, cur = '₹') {
  const a = amountOf(amount);
  const left = r2((Number(held) || 0) - (Number.isFinite(a) ? a : 0));
  if (left <= 0.004) return 'none · settled';
  return money(left, cur, { paise: 'always' });
}

/**
 * Web 5 words for a refusal on Undo return or Void bill.
 *   what  'undo' | 'void'
 *   refund  the client_refunds row (amount, method, date), when it was found
 */
export function refusalWords({ what = 'undo', refund = null, saleRef = '', clientName = '', isOwner = false, cur = '₹', formatDate = (d) => d }) {
  const title = what === 'void' ? `Sale ${saleRef ? `#${saleRef} ` : ''}has a refund` : 'This return has a refund';
  const who = clientName || (refund && !refund.client_id ? 'the customer' : 'the customer');
  const paid = refund
    ? `${money(refund.amount, cur)} was paid back ${refundMethodPhrase(refund.method)} to ${who}${refund.date ? ` on ${formatDate(refund.date)}` : ''}${what === 'void' ? ', with a return from this bill' : ''}. `
    : '';
  const rule = what === 'void'
    ? 'A bill with a refund cannot be voided while the refund stands.'
    : `A return with a refund cannot be undone while the refund stands.${isOwner ? ' Delete the refund first, then undo the return.' : ''}`;
  return {
    title,
    body: `${paid}${rule}`,
    fine: isOwner
      ? (what === 'void' ? 'After the refund is deleted, Void bill works as today.' : 'After the refund is deleted, Undo works as today.')
      : 'Ask the owner to delete the refund.',
  };
}

/** The lines of the Delete this refund? dialog (Web 4). */
export function deleteRefundLines(refund, clientName, cur = '₹', formatDate = (d) => d) {
  const where = String(refund?.method || 'CASH').toUpperCase() === 'CASH' ? 'cash book' : 'bank book';
  const kind = String(refund?.method || 'CASH').toUpperCase() === 'CASH' ? 'cash out' : `${refundMethodLabel(refund?.method)} out`;
  const lines = [
    { key: 'book', text: `The ${money(refund?.amount, cur)} ${kind} entry on ${formatDate(refund?.date)} comes off the ${where}.` },
  ];
  if (refund?.client_id) {
    lines.push({ key: 'credit', text: `${clientName || 'The customer'} has ${money(refund?.amount, cur, { paise: 'always' })} in advance with you again.` });
  }
  lines.push({ key: 'rule', text: 'A refund cannot be changed. To pay back a different amount, enter it again with Pay back credit.' });
  return lines;
}

/** Plain text of a refund slip, for Share slip (never sent by itself). */
export function refundSlipText({ refund, clientName, shopName, cur = '₹', formatDate = (d) => d, returnRef = '' }) {
  return [
    shopName || '',
    'Refund slip',
    `${refundTitle(refund, cur)}`,
    `To: ${clientName || 'Walk-in customer'}`,
    `Date: ${formatDate(refund?.date)}`,
    ...(returnRef ? [`For return #${returnRef}`] : []),
    ...(refund?.notes ? [`Note: ${refund.notes}`] : []),
    `Ref: ${refund?.id || ''}`,
  ].filter((l) => l !== '').join('\n');
}
