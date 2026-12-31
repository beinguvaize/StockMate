import { useEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import { useLater } from './useLater';
import { mayHaveCommitted } from '../lib/serverReach';
import { withTimeLimit } from '../lib/writeOutcome';
import { newSupplierPaymentId, paidOf } from '../lib/bills';
import { ANSWER_MS, dropNote, isOldNote, keepNote, markNote, mayBeAnswered, noticeOf, notesOf, onNote, sweepNotices, wasRead, wasSeen } from '../lib/billPaymentNotes';
import { holdForPayment, metOnTheWay, onPaymentOnTheWay, paymentOnTheWay, paymentsVersion } from '../lib/paymentOnTheWay';
import { formatCurrency, todayISOInAppTZ } from '../lib/utils';
import { paymentThere } from '../lib/supplierPaymentLookup';
import { addWay, supplierPaymentWay, wayOf, whichCounted, whichCounts } from '../lib/paidWay';
import { billNoShort } from '../lib/billNumbers';
import { fmtDate } from '../pages/purchases/lib/register';
import { voucherNo } from '../pages/purchases/lib/voucher';

/** The list shows this device's copy first; the server's rows come a moment later. */
export const LIST_WAIT_MS = 10000;

const STILL_OPEN = 'that had no answer is not there now, but it may still arrive: check this bill again before you pay.';

/**
 * One rule for every payment on a supplier's bill line (Purchases, supplier ledger): when the answer
 * was not a plain yes (lost, refused, found by looking it up), its line is not paid
 * again before the server has said what is paid on it AND the list shows that. An
 * old list still shows the whole due, and a second payment gets a new id.
 *
 * A payment whose answer was lost may also arrive after that read. Until it is seen
 * on the server, it is looked up again by its id before every further payment on
 * that bill (askLost).
 *
 * What is without a plain yes is noted on the device before it is sent
 * (lib/billPaymentNotes), so the rule holds after a reload and in another tab. A
 * note holds its bill until a good read, for a day at most; after that the person
 * is asked instead.
 *
 * The same amount on the same line again is sent under the lost payment's id: the server
 * takes an id once, so one of the two is recorded and never both. What arrives first
 * decides method and date: the question says so when they differ, and the page says which it was.
 *
 * And no payment starts while another one for the same bill is on its way, also one sent
 * from a page that was left (lib/paymentOnTheWay): the bill is held from the moment a
 * payment is sent, and read again when that one has ended.
 *
 *   hold(lines)      one flow takes the bill for all its payments: { by, letGo }, or null when
 *                    a payment for it is on its way. `by` goes with every payLine.
 *   payLine(p)       payPurchase, with the rule: holds the line at once. sentAs, without a plain yes: its id
 *   checkPaid()      when the flow has sent its last payment: reads the held lines
 *   askLost(lines, { amount, still })   before a payment of amount: 'go', 'no' (the person said no),
 *                    'stop' (the caller says so) or 'gone': still() says that the person has left
 *                    this payment, or the page is left. Then nothing is asked, sent or said.
 *   isHeld(lines)    one of them waits to be read, or for a payment sent elsewhere (onTheWay)
 *   onRead(ids)      the held lines are read, and the list shows it
 */
export function usePayCheck({ tenantId, purchases, bills, payPurchase, refetch, notify, unnotify, onRead, payName = 'Record payment' }) {
  // { no, ids, reading, paid, notes }   paid: line id -> money on the server, null when not read
  const [check, setCheck] = useState(null);
  const wait = useRef(new Set());
  const sending = useRef(new Set());   // payment ids this page is waiting for right now
  const notices = useRef(new Map());   // bill id -> its notice on the screen
  const last = useRef(0);
  const visit = useRef(0);             // another one once the page or the shop is left
  const [later] = useLater();

  const start = () => {
    last.current += 1;
    const now = { no: last.current, ids: [...wait.current], reading: true, paid: null };
    setCheck(now);
    return now;
  };

  // The payment without an answer that p is a second try of: same line, same amount.
  const unansweredTwin = (p) => notesOf(tenantId).find((n) => n.state !== 'refused' && !sending.current.has(n.id) && n.line === p.purchaseId && Math.abs(n.amount - p.amount) < 0.005);
  const me = useRef({});               // this page, for the payments it has on the way
  useSyncExternalStore(onPaymentOnTheWay, paymentsVersion, paymentsVersion);
  const hold = async (lines, supplierId) => {
    const by = {};
    const letGo = await holdForPayment({ lines: lines.map((l) => l.id), suppliers: [...new Set([supplierId, ...lines.map((l) => l.supplier_id)].filter(Boolean))], by, page: me.current });
    return letGo && { by, letGo };
  };
  // Sent from another page and not answered yet.
  const onTheWay = (lines) => (lines || []).some((l) => paymentOnTheWay({ lines: [l.id], suppliers: [l.supplier_id], page: me.current }));

  const payLine = async (p) => {
    if (p.by) return sendLine(p);
    const own = await hold([{ id: p.purchaseId }], p.supplierId);
    if (!own) return metOnTheWay();
    try { return await sendLine({ ...p, by: own.by }); } finally { own.letGo(); }
  };
  const sendLine = async (p) => {
    let res;
    const before = p.attemptId ? null : unansweredTwin(p);
    const id = p.attemptId || before?.id || newSupplierPaymentId();
    const now = wayOf({ method: p.method || 'CASH', date: p.date || todayISOInAppTZ() });
    const earlier = before || notesOf(tenantId).find((n) => n.id === id);
    sending.current.add(id);
    keepNote(tenantId, { id, line: p.purchaseId, amount: p.amount, at: Date.now(), state: 'sent', ways: addWay(earlier?.ways, now) });
    try { res = await payPurchase({ ...p, paymentId: id }) || {}; } catch (error) { res = { error }; }
    sending.current.delete(id);
    if (!res.held) wasSeen(tenantId, [p.purchaseId]);
    if (!res.error && earlier && !res.queued) {
      const what = `The payment of ${formatCurrency(p.amount)} ${onBills([{ line: p.purchaseId }])}`;
      supplierPaymentWay(id).then((is) => {
        const words = whichCounted(what, { ways: earlier.ways, now, is });
        if (words) notify(words, 'info', 0);
      });
    }
    if (!res.error) {
      if (!res.found) {
        dropNote(tenantId, id);
        return res;
      }
      markNote(tenantId, id, 'lost');   // refused, but looked up and there (payPurchase): gone once the list shows it
    } else if (res.held) {   // stopped before it was sent
      if (before) keepNote(tenantId, before); else dropNote(tenantId, id);
      return res;
    } else if (mayHaveCommitted(res.error)) markNote(tenantId, id, 'lost');
    else if (before) markNote(tenantId, id, 'lost', { ways: before.ways });   // that one may still arrive; this one is not recorded
    else markNote(tenantId, id, 'refused');
    wait.current.add(p.purchaseId);
    start();
    return { ...res, sentAs: id };
  };

  // Not before the list shows the bill: opened again with an old list, the page must still know.
  const settleNotes = (notes) => {
    for (const { id, becomes } of notes) { if (becomes) markNote(tenantId, id, becomes); else dropNote(tenantId, id); }
  };

  // Asked directly: the list's own re-read does not say when it failed.
  // before: the lines about to be paid, with what the person sees as paid. All of it still
  // so: 'same', and they are let go. Any other line that waits goes on waiting.
  // orAsk: when it cannot be read they are not held; the person is asked.
  const checkPaid = async (before = null, orAsk = false) => {
    if (!wait.current.size) return 'same';
    const now = start();
    const { ids } = now;
    let paid = null;
    let seen = 0;
    const notes = [];   // what each one becomes once the list shows its bill; null: gone
    try {
      const { supabase } = await import('../lib/supabase');
      const asked = notesOf(tenantId).filter((n) => ids.includes(n.line) && !sending.current.has(n.id));
      for (const n of asked) {
        const there = await paymentThere(supabase, n.id, n.line);
        if (!there) throw new Error('a payment could not be looked up');
        const known = there.amount || there.deleted || there.used;
        if (known && before?.has(n.line)) seen += 1;
        notes.push({ id: n.id, line: n.line, becomes: known || n.state === 'refused' || isOldNote(n) ? null : 'missing' });   // old: it does not arrive any more
      }
      const { data, error } = await withTimeLimit(supabase.from('purchases').select('id, paid_amount').in('id', ids));
      if (error) throw error;
      paid = new Map((data || []).map((row) => [row.id, paidOf(row)]));
    } catch (err) {
      console.error('[purchases] the bills could not be read again after a payment without a plain yes:', err);
    }
    if (now.no !== last.current) return 'replaced';
    const letGo = () => {
      for (const id of before.keys()) { wait.current.delete(id); wasRead(tenantId, id); }
      return ids.filter((id) => wait.current.has(id));
    };
    if (!paid) {
      const left = orAsk ? letGo() : ids;
      setCheck(left.length ? { ...now, ids: left, reading: false } : null);
      return 'failed';
    }
    const same = !!before && !seen && ids.every((id) => !before.has(id) || Math.abs(before.get(id) - (paid.get(id) || 0)) < 0.005);
    if (same) settleNotes(notes.filter((n) => before.has(n.line)));
    const left = same ? letGo() : ids;
    if (!left.length) { setCheck(null); return 'same'; }
    setCheck({ ...now, ids: left, paid, notes: notes.filter((n) => left.includes(n.line)) });
    later(() => setCheck((c) => (c?.no === now.no ? { ...c, reading: false } : c)), LIST_WAIT_MS);
    (async () => refetch?.())().catch((err) => console.error('[purchases] the list could not be read again:', err));
    return same ? 'same' : 'changed';
  };

  // A payment on one of the bills here, sent from a page that was left, has ended: the list may be older than it.
  const ended = useRef(null);
  useEffect(() => {
    ended.current = ({ lines, page }) => {
      if (page === me.current || !lines) return;   // a whole supplier: usePurchases reads the list again
      const here = lines.filter((id) => (purchases || []).some((row) => row.id === id));
      if (!here.length) return;
      for (const id of here) wait.current.add(id);
      checkPaid();
    };
  });
  useEffect(() => onPaymentOnTheWay((h) => { if (h) ended.current(h); }), []);

  // The lines whose figures on the list are not yet the server's.
  const { behind, state } = useMemo(() => {
    if (!check) return { behind: [], state: '' };
    const { ids, reading, paid } = check;
    if (!paid) return { behind: ids, state: reading ? '' : 'failed' };
    const listed = new Map((purchases || []).map((row) => [row.id, paidOf(row)]));
    const old = ids.filter((id) => (paid.has(id) ? !(listed.get(id) >= paid.get(id) - 0.005) : listed.has(id)));
    if (!old.length) return { behind: old, state: 'read' };
    // A line that is not on the list yet has no Pay button either.
    return { behind: old, state: !reading && old.some((id) => listed.has(id)) ? 'failed' : '' };
  }, [check, purchases]);

  const lostOn = (lines) => notesOf(tenantId).filter((n) => !sending.current.has(n.id) && (lines || []).some((x) => x.id === n.line));
  const sumOf = (list) => formatCurrency(list.reduce((t, l) => t + l.amount, 0));

  // slices: what is about to be sent, when that is known. These go under a lost payment's id (sendLine).
  const twinsIn = (open, slices) => slices.map((x) => ({ x, n: open.find((n) => n.id === unansweredTwin(x)?.id) })).filter((t) => t.n);
  const whichOf = (twins) => [...new Set(twins.map(({ x, n }) => whichCounts(n.ways, wayOf({ method: x.method || 'CASH', date: x.date || todayISOInAppTZ() }))))].join('');

  const billName = (b) => `${billNoShort(b) || voucherNo(b)}${b.date ? ` of ${fmtDate(b.date)}` : ''} (${b.supplier_name || 'supplier'})`;
  const onBills = (list) => {
    const names = (bills || []).filter((b) => b.lines.some((l) => list.some((n) => n.line === l.id))).map(billName);
    return names.length ? `on bill ${names.join(' and bill ')}` : 'here';
  };

  // For a notice about a bill: the plain line in its place when another tab settled the payment or read the bill.
  // What is paid in all is not known then, and is not asked for: only the payment is named.
  // The payment is on the list, and so is its money on the bill: the two are read apart. b: as it was before.
  const showsIt = (b, note) => ({ purchases: rows, payments }) => {
    const was = note && b.lines.find((l) => l.id === note.line);
    const now = was && rows.find((row) => row.id === was.id);
    return !!now && payments.some((p) => p.id === note.id) && paidOf(now) >= paidOf(was) + Number(note.amount) - 0.005;
  };
  const lineAfter = (b) => ({
    bill: b.id,
    instead: (note) => {
      const open = note?.state === 'missing';
      const what = note?.amount ? `The ${open ? '' : 'earlier '}payment of ${formatCurrency(note.amount)} on bill ${billName(b)}` : '';
      const id = notify(open && what ? `${what} ${STILL_OPEN}`
        : `${what ? `${what} has its answer now` : `A payment on bill ${billName(b)} had no plain yes`}. Look at what is paid on the bill before you pay it again.`, 'info', 0);
      noticeOf(tenantId, { ...lineAfter(b), about: `after:${b.id}`, seen: b.lines.map((l) => l.id), ids: open ? [note.id] : [], onList: showsIt(b, note), supplier: b.supplier_id, takeAway: () => unnotify?.(id) });
    },
  });

  const askLost = async (lines, { amount, still = () => true, slices = [] }) => {
    const open = lostOn(lines);
    if (!open.length) return 'go';
    const here = visit.current;
    for (const n of open) wait.current.add(n.line);
    const before = new Map(lines.map((row) => [row.id, paidOf(row)]));
    const orAsk = open.every(isOldNote);
    const said = await checkPaid(before, orAsk);
    if (visit.current !== here || !still()) return 'gone';
    if (said === 'failed' && orAsk) {
      const again = twinsIn(open, slices);
      return window.confirm(`An earlier payment of ${sumOf(open)} ${onBills(open)} had no clear answer, and the server cannot be asked about it now. Look at the bill's payments first: if it is there, do not pay it again. ${again.length ? `The payment of ${sumOf(again.map((t) => t.n))} now counts as that same payment: if that one is recorded, this one is not recorded as well.${whichOf(again)} ` : ''}Pay ${formatCurrency(amount)} now all the same?`) ? 'go' : 'no';
    }
    if (said !== 'same') return 'stop';
    const left = lostOn(lines);
    if (!left.length) return 'go';
    const twins = twinsIn(left, slices);
    if (twins.length) {
      const same = twins.map((t) => t.n);
      const rest = left.filter((n) => !same.includes(n));
      const more = amount - same.reduce((t, n) => t + n.amount, 0);
      const counts = more > 0.005
        ? `You are paying ${formatCurrency(amount)} now. ${sumOf(same)} of it counts as that same payment, so that part is recorded once, also when the earlier one still arrives; the other ${formatCurrency(more)} is recorded as well.`
        : 'This one counts as that same payment: only one of them is recorded, also when the earlier one still arrives.';
      const others = !rest.length ? '' : rest.length === 1
        ? ` Another one, of ${sumOf(rest)}, had no answer either: it may still arrive, and is then recorded as well.`
        : ` ${rest.length} others, ${sumOf(rest)} together, had no answer either: they may still arrive, and are then recorded as well.`;
      return window.confirm(`An earlier payment of ${sumOf(same)} ${onBills(same)} had no answer and is not on the server. ${counts}${whichOf(twins)} If you mean to pay ${sumOf(same)} twice, record the second one after this.${others} Go on?`) ? 'go' : 'no';
    }
    return window.confirm(`An earlier payment of ${sumOf(left)} ${onBills(left)} had no answer and is not on the server. It may still arrive, and then both are recorded. Pay ${formatCurrency(amount)} now all the same?`) ? 'go' : 'no';
  };

  useEffect(() => {
    // A payment that failed since this was drawn has started a newer check, with these lines in it.
    if (!state || check.no !== last.current) return;
    // One notice for each bill: a new one takes the place of the one before.
    const say = (key, text, type) => {
      if (notices.current.has(key)) unnotify?.(notices.current.get(key));
      const id = notify(text, type, 0);
      notices.current.set(key, id);
      return id;
    };
    const ids = state === 'failed' ? behind : check.ids;
    const mine = (bills || []).filter((b) => b.lines.some((l) => ids.includes(l.id)));
    if (state === 'failed') {
      const words = `could not be read again after its last payment, so it cannot be paid yet. ${payName ? `Open "${payName}" on it and press "Reload and check".` : 'It is read again before the next payment.'}`;
      // Until they are read, here or anywhere else.
      const sayFailed = (key, lines, text, after = null) => {
        const shown = say(key, text, 'error');
        noticeOf(tenantId, { ...after, about: `failed:${key}`, lines, held: () => lines.some((id) => wait.current.has(id)), takeAway: () => unnotify?.(shown) });
      };
      for (const b of mine) sayFailed(b.id, b.lines.map((l) => l.id).filter((id) => ids.includes(id)), `Bill ${billName(b)} ${words}`, lineAfter(b));
      if (!mine.length) sayFailed('', ids, `The bill ${words}`);
      return;
    }
    settleNotes(check.notes);
    for (const id of ids) { wait.current.delete(id); wasRead(tenantId, id); }
    setCheck(null);
    onRead(ids);
    for (const b of mine) {
      const open = lostOn(b.lines);
      const shown = say(b.id, `Read again from the server: ${formatCurrency(b.paid)} is paid on bill ${billName(b)}, ${formatCurrency(b.due)} is still due.`
        + (open.length ? ` The payment of ${sumOf(open)} ${STILL_OPEN}` : ''), 'info');
      // Until they are settled; what was paid is then no longer as this one says, so it is not said again.
      const speaksOf = (list, id) => noticeOf(tenantId, {
        ...lineAfter(b), about: `bill:${b.id}`, ids: list.map((n) => n.id), takeAway: () => unnotify?.(id),
        again: (rest) => {
          const next = notify(`The payment of ${sumOf(rest)} on bill ${billName(b)} ${STILL_OPEN}`, 'info', 0);
          if ((notices.current.get(b.id) ?? id) === id) notices.current.set(b.id, next);   // else another one took this one's place
          speaksOf(rest, next);
        },
      });
      if (open.length) speaksOf(open, shown);
    }
  // eslint-disable-next-line react-hooks/exhaustive-deps -- once for each answer
  }, [state, check]);

  // Another shop, or the page is left: nothing of the last one stays, and a late answer is nobody's.
  useEffect(() => () => {
    wait.current = new Set(); sending.current = new Set(); notices.current = new Map(); last.current += 1; visit.current += 1;
    setCheck(null);
  }, [tenantId]);

  // Another tab settled a payment: the list here is older than the bill.
  const [heard, setHeard] = useState(0);
  // One that could not be read here, and was read there: read here as well.
  const again = useRef(null);
  useEffect(() => {
    again.current = (note) => {
      if (state === 'failed' && (!note || (note.state === 'missing' && wait.current.has(note.line)))) checkPaid();
      else if (!note) refetch?.();
    };
  });
  useEffect(() => onNote(tenantId, (note) => { if (note) setHeard((n) => n + 1); again.current?.(note); }), [tenantId]);
  // Said on a page that was left, and no payment holds it any more.
  useEffect(() => { sweepNotices(tenantId); }, [tenantId]);

  // Notes from before a reload, or from another tab: their bills are held and read, as after a payment here.
  useEffect(() => {
    const listed = new Set((bills || []).flatMap((b) => b.lines.map((l) => l.id)));
    const open = notesOf(tenantId).filter((n) => listed.has(n.line) && n.state !== 'missing' && !isOldNote(n) && !sending.current.has(n.id) && !wait.current.has(n.line));
    const ready = open.filter((n) => !mayBeAnswered(n));
    if (ready.length) {
      for (const n of ready) wait.current.add(n.line);
      checkPaid();
    }
    if (ready.length === open.length) return undefined;
    const t = setTimeout(() => setHeard((n) => n + 1), ANSWER_MS);
    return () => clearTimeout(t);
  // eslint-disable-next-line react-hooks/exhaustive-deps -- checkPaid is new on every render
  }, [tenantId, bills, heard]);

  return { lineAfter, payLine, hold, onTheWay, checkPaid, askLost, isHeld: (lines) => onTheWay(lines) || (lines || []).some((l) => behind.includes(l.id)), reading: !!check?.reading };
}
