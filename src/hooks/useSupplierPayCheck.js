import { useEffect, useRef } from 'react';
import { mayHaveCommitted } from '../lib/serverReach';
import { newSupplierPaymentId, paymentRoot } from '../lib/bills';
import { dropNote, isOldNote, keepNote, markNote, noticeOf, notesOf, onNote, supplierKey, wasSeen } from '../lib/billPaymentNotes';
import { notLookedUp, notSent, wholePaymentThere } from '../lib/supplierPaymentLookup';
import { ON_THE_WAY, holdForPayment } from '../lib/paymentOnTheWay';
import { addWay, supplierPaymentWay, wayOf, whichCounted, whichCounts } from '../lib/paidWay';
import { formatCurrency, todayISOInAppTZ } from '../lib/utils';

/**
 * The rule of usePayCheck for a payment to the whole supplier (paySupplier).
 *
 * The server takes an id once, so "Try again" in the open dialog is safe. A payment
 * made in a dialog opened again has a new id. So a payment without a plain yes is noted
 * on the device before it is sent, and until the list shows it, it is looked up before
 * any further payment to that supplier, on whichever page:
 *
 *   on the server      nothing is sent: what is owed is less than the list says
 *   not there          asked first. The same amount again goes under the id of the lost one of that
 *                      amount, so only one of the two is recorded; another amount has its own id.
 *                      More than a day after it was sent it does not arrive any more: it is
 *                      forgotten, nothing is asked, and the next payment has its own id
 *   cannot be asked    nothing is sent; after a day the person decides
 *
 * The supplier is held (lib/paymentOnTheWay) before anything is looked up or asked: a payment
 * that is still on its way, here or in another tab, is waited for, not asked about.
 *
 *   pay(p, { still, askFirst })    paySupplier with the rule. { stopped: words }: nothing was sent.
 *                                  askFirst: what else must say 'go' (a bill of theirs that waits)
 *   ask(supplierId, { amount, still })   for a payment on their bills: { say: 'go' | 'no' | 'stop' | 'gone', words }
 *   recheck(supplierId)            looks their open payments up and says what it found
 *   onShown(supplierIds)           the list now shows a payment that was open: old figures go
 */
export function useSupplierPayCheck({ tenantId, supplierPayments, paySupplier, refetch, notify, unnotify, nameOf, onShown }) {
  const sending = useRef(new Set());   // payment ids this page is waiting for right now
  const sentAs = useRef(new Map());    // the dialog's id -> the id it went under
  const visit = useRef(0);             // another one once the page or the shop is left
  const turned = useRef(new Map());    // supplier -> how often the list came to show an open payment
  const latest = useRef({});
  useEffect(() => { latest.current = { refetch, notify, nameOf, onShown }; });

  const openOn = (supplierId) => notesOf(tenantId).filter((n) => n.supplier === supplierId && !sending.current.has(n.id));
  const sumOf = (list) => formatCurrency(list.reduce((t, n) => t + Number(n.amount), 0));
  const reread = () => {
    (async () => latest.current.refetch?.())().catch((err) => console.error('[suppliers] the list could not be read again:', err));
  };

  const lookUp = async (open) => {
    const { supabase } = await import('../lib/supabase');
    const out = { there: [], deleted: [], missing: [], gone: [], unread: [] };
    for (const n of open) out[await wholePaymentThere(supabase, n.id) || 'unread'].push(n);
    for (const n of out.deleted) dropNote(tenantId, n.id);
    out.gone = out.missing.filter(isOldNote);   // asked now, and not there a day after it was sent: it does not arrive any more
    out.missing = out.missing.filter((n) => !isOldNote(n));
    for (const n of out.gone) dropNote(tenantId, n.id);
    for (const n of out.missing) markNote(tenantId, n.id, 'missing');
    if (out.there.length || out.deleted.length) reread();
    return out;
  };

  const ask = async (supplierId, { amount, still = () => true, whole = false, now: way = null }) => {
    const open = openOn(supplierId);
    if (!open.length) return { say: 'go' };
    const now = () => `${visit.current}.${turned.current.get(supplierId) || 0}`;
    const here = now();
    const found = await lookUp(open);
    if (now() !== here || !still()) return { say: 'gone', words: 'Nothing was sent.' };
    if (found.there.length) {
      for (const n of found.there) markNote(tenantId, n.id, 'stopped');
      return { say: 'stop', words: `Nothing was sent: the earlier payment of ${sumOf(found.there)} to ${nameOf(supplierId)} is recorded, and the list does not show it yet. It is being read again: look at what is owed first.` };
    }
    if (found.deleted.length) {
      return { say: 'stop', words: `Nothing was sent: the earlier payment of ${sumOf(found.deleted)} to ${nameOf(supplierId)} was recorded, and has been changed or deleted since. The list is being read again: look at what is owed first.` };
    }
    const yes = (words) => (window.confirm(words) ? { say: 'go' } : { say: 'no', words: 'Nothing was sent.' });
    if (found.unread.length) {
      if (!found.unread.every(isOldNote)) {
        return { say: 'stop', words: `Nothing was sent: an earlier payment of ${sumOf(found.unread)} to ${nameOf(supplierId)} had no clear answer, and the server could not be asked about it now. Try again in a moment.` };
      }
      return yes(`An earlier payment of ${sumOf(found.unread)} to ${nameOf(supplierId)} had no clear answer, and the server cannot be asked about it now. Look at their payments first: if it is there, do not pay it again. Pay ${formatCurrency(amount)} now all the same?`);
    }
    if (!found.missing.length) return { say: 'go' };
    const twin = whole && found.missing.find((n) => Math.abs(n.amount - amount) < 0.005);
    if (twin) {
      const rest = found.missing.filter((n) => n !== twin);
      const others = !rest.length ? '' : rest.length === 1
        ? ` Another one, of ${sumOf(rest)}, had no answer either: it may still arrive, and is then recorded as well.`
        : ` ${rest.length} others, ${sumOf(rest)} together, had no answer either: they may still arrive, and are then recorded as well.`;
      const answer = yes(`An earlier payment of ${sumOf([twin])} to ${nameOf(supplierId)} had no answer and is not on the server. This one counts as that same payment: only one of them is recorded, also when the earlier one still arrives. If you mean to pay ${sumOf([twin])} twice, record the second one after this.${whichCounts(twin.ways, way)}${others} Go on?`);
      return answer.say === 'go' ? { say: 'go', id: twin.id } : answer;
    }
    return yes(`An earlier payment of ${sumOf(found.missing)} to ${nameOf(supplierId)} had no answer and is not on the server. It may still arrive, and then both are recorded. Pay ${formatCurrency(amount)} now all the same?`);
  };

  const pay = async (p, how = {}) => {
    const by = {};
    const letGo = await holdForPayment({ suppliers: [p.supplierId], by });
    if (!letGo) return { stopped: `Nothing was sent: ${ON_THE_WAY}.` };
    try { return await sendWhole({ ...p, by }, how); } finally { letGo(); }
  };
  const sendWhole = async (p, { still, askFirst }) => {
    const way = wayOf({ method: p.method || 'CASH', date: p.date || todayISOInAppTZ() });
    let id = sentAs.current.get(p.id);   // "Try again": the same payment, already asked about
    if (!id) {
      const said = await ask(p.supplierId, { amount: p.amount, still, whole: true, now: way });
      if (said.say !== 'go') return { stopped: said.words };
      const other = askFirst ? await askFirst() : null;
      if (other) return { stopped: other };
      // An id that already stands for an earlier amount is not used for this one.
      id = said.id || (notesOf(tenantId).some((n) => n.id === p.id) ? newSupplierPaymentId() : p.id);
    }
    const before = notesOf(tenantId).find((n) => n.id === id);
    sending.current.add(id);
    keepNote(tenantId, { id, supplier: p.supplierId, amount: p.amount, at: Date.now(), state: 'sent', ways: addWay(before?.ways, way) });
    let res;
    try { res = await paySupplier({ ...p, id }) || {}; } catch (error) { res = { error }; }
    // A refusal is not taken on its word: it may answer a second arrival of what was recorded.
    if (res.error && !res.held && !mayHaveCommitted(res.error) && !notSent(res.error)) {
      const { supabase } = await import('../lib/supabase');
      let why;
      const there = await wholePaymentThere(supabase, id, (readError) => { why = readError; });
      if (there === 'there') { res = { success: true, id, found: true }; reread(); }
      else if (!there) res = { error: notLookedUp(why) };
    }
    sending.current.delete(id);
    if (!res.held) wasSeen(tenantId, [supplierKey(p.supplierId)]);
    sentAs.current.delete(p.id);
    if (!res.error) {
      dropNote(tenantId, id);
      // The server says a plain yes to both tries: which one it has is read.
      if (before && !res.queued) {
        supplierPaymentWay(id).then((is) => {
          const words = whichCounted(`The payment of ${formatCurrency(p.amount)} to ${latest.current.nameOf(p.supplierId)}`, { ways: before.ways, now: way, is });
          if (words) latest.current.notify(words, 'info', 0);
        });
      }
    } else if (mayHaveCommitted(res.error)) {
      markNote(tenantId, id, 'lost');
      sentAs.current.set(p.id, id);
      reread();
    } else if (before) keepNote(tenantId, before);   // that one may still arrive
    else dropNote(tenantId, id);
    return res;
  };

  // A notice about an open payment, until it is settled. Settled by another tab, which says it there only: a plain
  // line takes its place, until the supplier is paid, or opened with the payment on the list (useOpenedLines). What is paid in all is not known then, nor asked for.
  const sayUntilSettled = (supplierId, list, words, type) => {
    const name = latest.current.nameOf(supplierId);
    const shown = latest.current.notify(`The payment of ${sumOf(list)} to ${name} ${words}`, type, 0);
    noticeOf(tenantId, {
      about: `${supplierKey(supplierId)}:${type}`, ids: list.map((n) => n.id), takeAway: () => unnotify?.(shown),
      again: (left) => sayUntilSettled(supplierId, left, words, type),
      bill: supplierKey(supplierId),
      instead: (note) => {
        const line = latest.current.notify(`The earlier payment ${note?.amount ? `of ${formatCurrency(note.amount)} ` : ''}to ${name} has its answer now. Look at what is paid before you pay again.`, 'info', 0);
        noticeOf(tenantId, {
          about: `after:${supplierKey(supplierId)}`, seen: [supplierKey(supplierId)], supplier: supplierId, takeAway: () => unnotify?.(line),
          onList: ({ payments }) => !!note && payments.some((p) => paymentRoot(p.id) === note.id),
        });
      },
    });
  };

  const recheck = async (supplierId) => {
    const open = openOn(supplierId);
    if (!open.length) { await refetch?.(); return; }
    const here = visit.current;
    const found = await lookUp(open);
    if (visit.current !== here) return;
    const say = (list, words, type) => { if (list.length) notify(`The payment of ${sumOf(list)} to ${nameOf(supplierId)} ${words}`, type, 0); };
    say(found.there, 'is recorded. What is owed is being read again.', 'info');
    say(found.deleted, 'was recorded, and has been changed or deleted since.', 'info');
    if (found.missing.length) sayUntilSettled(supplierId, found.missing, 'is not on the server now. It may still arrive: it is looked up again before the next payment.', 'info');
    say(found.gone, 'is not on the server, more than a day after it was sent: it was not recorded.', 'info');
    if (found.unread.length) sayUntilSettled(supplierId, found.unread, 'could not be looked up. It is looked up again before the next payment.', 'error');
    for (const n of found.there) markNote(tenantId, n.id, 'told');
    if (!found.there.length && !found.deleted.length) reread();
  };

  // The list shows it: from now on its figures are right.
  useEffect(() => {
    const shown = new Set((supplierPayments || []).map((p) => paymentRoot(p.id)));
    const seen = notesOf(tenantId).filter((n) => n.supplier && shown.has(n.id) && !sending.current.has(n.id));
    if (!seen.length) return;
    for (const n of seen) {
      turned.current.set(n.supplier, (turned.current.get(n.supplier) || 0) + 1);
      dropNote(tenantId, n.id);
      sentAs.current.forEach((id, own) => { if (id === n.id) sentAs.current.delete(own); });
      if (n.state === 'told') continue;
      const words = `he earlier payment of ${sumOf([n])} to ${latest.current.nameOf(n.supplier)} is recorded, and the list shows it now.`;
      latest.current.notify(n.state === 'stopped' ? `Nothing was sent: t${words} Look at what is owed first.` : `T${words}`, 'info', 0);
    }
    latest.current.onShown?.(seen.map((n) => n.supplier));
  }, [supplierPayments, tenantId]);

  // Another tab settled one: the list here is older than that.
  useEffect(() => onNote(tenantId, (note) => { if (!note) latest.current.refetch?.(); }), [tenantId]);

  // Another shop, or the page is left: a late answer is nobody's.
  useEffect(() => () => { visit.current += 1; sending.current = new Set(); sentAs.current = new Map(); }, [tenantId]);

  return { pay, ask, recheck };
}
