import { useEffect, useMemo, useRef, useState, useSyncExternalStore } from 'react';
import { useLater } from '../../../hooks/useLater';
import { mayHaveCommitted } from '../../../lib/serverReach';
import { withTimeLimit } from '../../../lib/writeOutcome';
import { paidOf } from '../../../lib/bills';
import { holdForPayment, metOnTheWay, onPaymentOnTheWay, paymentOnTheWay, paymentsVersion } from '../../../lib/paymentOnTheWay';
import { formatCurrency } from '../../../lib/utils';
import { paymentThere } from '../../../lib/supplierPaymentLookup';
import { fmtDate } from './register';
import { voucherNo } from './voucher';

/** The list shows this device's copy first; the server's rows come a moment later. */
export const LIST_WAIT_MS = 10000;

/**
 * One rule for every supplier payment sent from the Purchases page: when the answer
 * was not a plain yes (lost, refused, found by looking it up), its line is not paid
 * again before the server has said what is paid on it AND the list shows that. An
 * old list still shows the whole due, and a second payment gets a new id.
 *
 * A payment whose answer was lost may also arrive after that read. Until it is seen
 * on the server, it is looked up again by its id before every further payment on
 * that bill (askLost).
 *
 * And no payment starts while another one for the same bill is on its way, also one sent
 * from a page that was left (lib/paymentOnTheWay): the bill is held from the moment a
 * payment is sent, and read again when that one has ended.
 *
 *   hold(lines)      one flow takes the bill for all its payments: { by, letGo }, or null when
 *                    a payment for it is on its way. `by` goes with every payLine.
 *   payLine(p)       payPurchase, with the rule: holds the line at once
 *   checkPaid()      when the flow has sent its last payment: reads the held lines
 *   askLost(lines, { amount, still })   before a payment of amount: 'go', 'no' (the person said no),
 *                    'stop' (the caller says so) or 'gone': still() says that the person has left
 *                    this payment, or the page is left. Then nothing is asked, sent or said.
 *   isHeld(lines)    one of them waits to be read, or for a payment sent elsewhere (onTheWay)
 *   onRead(ids)      the held lines are read, and the list shows it
 */
export function usePayCheck({ purchases, bills, payPurchase, refetch, notify, unnotify, onRead }) {
  // { no, ids, reading, paid }   paid: line id -> money on the server, null when not read
  const [check, setCheck] = useState(null);
  const wait = useRef(new Set());
  const lost = useRef(new Map());      // payment id -> { purchaseId, amount }: no answer, not seen on the server
  const notices = useRef(new Map());   // bill id -> its notice on the screen
  const last = useRef(0);
  const visit = useRef(0);             // another one once the page is left
  const [later] = useLater();

  const start = () => {
    last.current += 1;
    const now = { no: last.current, ids: [...wait.current], reading: true, paid: null };
    setCheck(now);
    return now;
  };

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
    try { res = await payPurchase(p) || {}; } catch (error) { res = { error }; }
    const id = res.id || p.attemptId;
    if (!res.error) {
      lost.current.delete(id);
      if (!res.found) return res;   // found: refused, but looked up and there (payPurchase)
    } else if (id && mayHaveCommitted(res.error)) lost.current.set(id, { purchaseId: p.purchaseId, amount: p.amount });
    wait.current.add(p.purchaseId);
    start();
    return res;
  };

  // Asked directly: the list's own re-read does not say when it failed.
  // before: the lines about to be paid, with what the person sees as paid. All of it still
  // so: 'same', and they are let go. Any other line that waits goes on waiting.
  const checkPaid = async (before = null) => {
    if (!wait.current.size) return 'same';
    const now = start();
    const { ids } = now;
    let paid = null;
    let seen = 0;
    try {
      const { supabase } = await import('../../../lib/supabase');
      for (const [id, { purchaseId }] of [...lost.current].filter(([, l]) => ids.includes(l.purchaseId))) {
        const there = await paymentThere(supabase, id, purchaseId);
        if (!there) throw new Error('a payment could not be looked up');
        if (there.amount || there.deleted || there.used) { lost.current.delete(id); if (before?.has(purchaseId)) seen += 1; }
      }
      const { data, error } = await withTimeLimit(supabase.from('purchases').select('id, paid_amount').in('id', ids));
      if (error) throw error;
      paid = new Map((data || []).map((row) => [row.id, paidOf(row)]));
    } catch (err) {
      console.error('[purchases] the bills could not be read again after a payment without a plain yes:', err);
    }
    if (now.no !== last.current) return 'replaced';
    if (!paid) { setCheck({ ...now, reading: false }); return 'failed'; }
    const same = !!before && !seen && ids.every((id) => !before.has(id) || Math.abs(before.get(id) - (paid.get(id) || 0)) < 0.005);
    if (same) for (const id of before.keys()) wait.current.delete(id);
    const left = ids.filter((id) => wait.current.has(id));
    if (!left.length) { setCheck(null); return 'same'; }
    setCheck({ ...now, ids: left, paid });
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

  const lostOn = (lines) => [...lost.current.values()].filter((l) => (lines || []).some((x) => x.id === l.purchaseId));
  const sumOf = (list) => formatCurrency(list.reduce((t, l) => t + l.amount, 0));

  const billName = (b) => `${b.bill_no || voucherNo(b)}${b.date ? ` of ${fmtDate(b.date)}` : ''} (${b.supplier_name || 'supplier'})`;
  const onBills = (list) => {
    const names = (bills || []).filter((b) => b.lines.some((l) => list.some((x) => x.purchaseId === l.id))).map(billName);
    return names.length ? `on bill ${names.join(' and bill ')}` : 'here';
  };

  const askLost = async (lines, { amount, still = () => true }) => {
    const open = lostOn(lines);
    if (!open.length) return 'go';
    const here = visit.current;
    for (const l of open) wait.current.add(l.purchaseId);
    const before = new Map(lines.map((row) => [row.id, paidOf(row)]));
    const said = await checkPaid(before);
    if (visit.current !== here || !still()) return 'gone';
    if (said !== 'same') return 'stop';
    return window.confirm(`An earlier payment of ${sumOf(lostOn(lines))} ${onBills(open)} had no answer and is not on the server. It may still arrive, and then both are recorded. Pay ${formatCurrency(amount)} now all the same?`) ? 'go' : 'no';
  };

  // The page is left: an answer that comes later is nobody's.
  useEffect(() => () => { visit.current += 1; last.current += 1; }, []);

  useEffect(() => {
    // A payment that failed since this was drawn has started a newer check, with these lines in it.
    if (!state || check.no !== last.current) return;
    // One notice for each bill: a new one takes the place of the one before.
    const say = (key, text, type) => {
      if (notices.current.has(key)) unnotify?.(notices.current.get(key));
      notices.current.set(key, notify(text, type, 0));
    };
    const ids = state === 'failed' ? behind : check.ids;
    const mine = (bills || []).filter((b) => b.lines.some((l) => ids.includes(l.id)));
    if (state === 'failed') {
      const words = 'could not be read again after its last payment, so it cannot be paid yet. Open "Record payment" on it and press "Reload and check".';
      for (const b of mine) say(b.id, `Bill ${billName(b)} ${words}`, 'error');
      if (!mine.length) say('', `The bill ${words}`, 'error');
      return;
    }
    for (const id of ids) wait.current.delete(id);
    setCheck(null);
    onRead(ids);
    for (const b of mine) {
      const open = lostOn(b.lines);
      say(b.id, `Read again from the server: ${formatCurrency(b.paid)} is paid on bill ${billName(b)}, ${formatCurrency(b.due)} is still due.`
        + (open.length ? ` The payment of ${sumOf(open)} that had no answer is not there now, but it may still arrive: check this bill again before you pay.` : ''), 'info');
    }
  // eslint-disable-next-line react-hooks/exhaustive-deps -- once for each answer
  }, [state, check]);

  return { payLine, hold, onTheWay, checkPaid, askLost, isHeld: (lines) => onTheWay(lines) || (lines || []).some((l) => behind.includes(l.id)), reading: !!check?.reading };
}
