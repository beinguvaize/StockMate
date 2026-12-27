import { useEffect, useRef, useState } from 'react';
import { classifyWrite } from '../lib/serverReach';
import { withTimeLimit } from '../lib/writeOutcome';
import { checkPayment } from '../lib/clientPaymentCheck';
import { ARRIVING_MS, amountsTried, keepPending, mayStillArrive, onPending, pendingPayment, unsurePayment } from '../lib/unsurePayments';
import { canTakePlace, isSamePayment, payingClient, paymentParty } from '../lib/invoicePayment';
import { isElectron, localFirstEnabled } from '../lib/offline/mode';
import { formatCurrency } from '../lib/utils';
import { useLater } from './useLater';

// Invoices whose last payment here had no plain yes and which were not read since (shop|invoice). A page opened again asks.
const unread = new Set();
// Where a payment is queued on the device, nobody reads the server's answer to it (lib/invoicePayment).
const isQueued = () => isElectron() || localFirstEnabled();
/** What will happen to the next payment while an earlier one may still arrive. */
const nextOne = (prior, invoice) => {
  if (!isQueued()) return ': only one of the two is ever recorded.';
  return canTakePlace(prior, invoice)
    ? '. The same amount again takes its place, and only one of the two is recorded; any other amount is recorded as well.'
    : '. If the earlier one is saved after all, both are recorded.';
};
// Refused on this device, before anything was sent: the figures are as they were.
const neverSent = (error) => !!(error?.local || error?.held || error?.code === 'LOCAL_WRITE_FAILED');

/**
 * Record payment on one invoice, for the list and the invoice's page: after a payment
 * without a plain yes (lost, refused) the payment is looked up and the invoice read again
 * from the server before the next one is offered. So is an invoice whose client has a
 * payment without an answer, from any page, before a reload or in another tab.
 *
 *   hold        null, or { state, error, words }
 *                 reading   nothing can be recorded; ends by itself (each read has a time limit)
 *                 failed    could not be read: "Try again", or record after a question
 *                 read      words: what was found
 *   pay(amount) { ok }, { error } to show, { checking } when `hold` says it, { stopped }: the person said no
 *   check()     "Try again"
 *   onFound()   the earlier payment is on the server: what was typed is out of date
 *
 * A walk-in bill's payment cannot be looked up by its id. The invoice is read, and the same
 * id makes sure that the next one is recorded only if the earlier one was not.
 */
export function useInvoicePay({ tenantId, invoice, bills, clientName, refreshRecords, refetch, recordPayment, notify, onFound }) {
  const sale = (bills || []).find((s) => s.id === invoice?.sale_id) || null;
  const clientId = payingClient(invoice, sale);
  const party = tenantId ? paymentParty(invoice, sale) : null;
  const key = party ? `${tenantId}|${invoice.id}` : null;
  const [found, setHold] = useState(null);
  const hold = found && found.key === key ? found : null;
  const turn = useRef(0);          // another one for each check, and once this invoice is left
  const busy = useRef(false);      // a payment or a check of this page writes the note itself
  const here = useRef(true);       // false once the page is left
  const [later] = useLater();
  useEffect(() => { here.current = true; return () => { here.current = false; }; }, []);

  const readAgain = async () => {
    try {
      const { ok } = await withTimeLimit(refreshRecords
        ? refreshRecords({ invoiceIds: [invoice.id], saleIds: [invoice.sale_id], clientIds: [clientId] })
        : Promise.resolve(refetch?.()).then(() => ({ ok: true }))) || {};
      return ok !== false;
    } catch (err) {
      console.error('[invoices] the invoice could not be read again after a payment without a plain yes:', err);
      return false;
    }
  };

  const check = async ({ quiet = false, error = null } = {}) => {
    turn.current += 1;
    const no = turn.current;
    const pending = pendingPayment(tenantId, party);
    unread.add(key);
    setHold({ key, state: 'reading', error });
    if (mayStillArrive(pending)) {   // its own page may still get the answer; the note then tells
      later(() => { if (no === turn.current) check({ quiet, error }); }, Math.max(0, pending.at + ARRIVING_MS - Date.now()) + 50);
      return;
    }
    busy.current = true;
    let looked = null;
    if (pending && clientId) {
      const { supabase } = await import('../lib/supabase');
      looked = await checkPayment(supabase, tenantId, clientId);
    }
    const read = await readAgain();   // after the look-up: a payment found is in these figures
    if (read && looked?.state !== 'failed') {
      unread.delete(key);
      const now = pendingPayment(tenantId, party);
      if (!clientId && now && now.id === pending?.id) keepPending(tenantId, party, { ...now, sending: false, checked: true });
    }
    if (no === turn.current) busy.current = false;   // not before: writing the note tells this page too
    if (no !== turn.current || !here.current) return;
    if (!read || looked?.state === 'failed') { setHold({ key, state: 'failed', error }); return; }
    const whose = pending && `payment of ${looked?.amount ? formatCurrency(looked.amount) : amountsTried(pending).map((a) => formatCurrency(a)).join(' or ')}${clientName ? ` from ${clientName}` : ''}`;
    if (looked?.state === 'found' || looked?.state === 'deleted') {
      setHold(null);
      notify(`The earlier ${whose} was saved${looked.state === 'deleted' ? ' and has been deleted since' : ''}. What is due is read again from the server.`, 'info', 0);
      onFound?.();
      return;
    }
    const words = !pending || quiet ? '' : clientId
      ? `The ${whose} is not on the server, and what is due is read again. Record it again if it was paid${nextOne(pending, invoice)}`
      : `The server cannot say whether the ${whose} was saved. What is paid and due is read again: look there first. If it is missing, record it again${nextOne(pending, invoice)}`;
    setHold(words ? { key, state: 'read', words } : null);
  };
  const latest = useRef(check);
  useEffect(() => { latest.current = check; });

  // Opened, or opened again; and when another page or tab sends or settles a payment of this client.
  useEffect(() => {
    if (!key) return undefined;
    busy.current = false;
    const before = pendingPayment(tenantId, party);
    if (before || unread.has(key)) latest.current({ quiet: !before || !!before.checked });
    const stop = onPending(tenantId, party, () => { if (!busy.current) latest.current({ quiet: true }); });
    return () => { stop(); turn.current += 1; };
  }, [key, tenantId, party]);

  /** May this one go? null, or what pay returns instead. */
  const stopped = (amount) => {
    const failed = hold?.state === 'failed';
    if (hold?.state === 'reading') return { checking: true };
    const prior = pendingPayment(tenantId, party);
    if (!failed && unsurePayment(tenantId, party)) { check(); return { checking: true }; }   // from another tab, just now
    const queued = isQueued();
    if (!failed && !(prior && queued)) return null;
    const ask = !prior
      ? `This invoice could not be read again after its last payment, so what is due here may be old. Record ${formatCurrency(amount)} all the same?`
      : `An earlier payment of ${formatCurrency(prior.amount)} had no answer${failed ? ' and cannot be looked up now' : ''}. ${!queued || isSamePayment(prior, { invoice, amount })
        ? 'This one takes its place: if the earlier one is saved, this one is not recorded as well.'
        : 'If it is saved after all, both are recorded.'} Record ${formatCurrency(amount)} now?`;
    if (!window.confirm(ask)) return { stopped: true };
    if (prior && !prior.checked) keepPending(tenantId, party, { ...prior, sending: false, checked: true });
    return null;
  };

  const pay = async (amount) => {
    if (busy.current) return { checking: true };
    busy.current = true;
    const no = turn.current;
    let res;
    try {
      const not = key ? stopped(amount) : null;
      if (not) { if (no === turn.current) busy.current = false; return not; }
      setHold(null);
      if (key) unread.add(key);
      res = await recordPayment(invoice, amount);
    } catch (error) { res = { error }; }
    if (no === turn.current) busy.current = false;
    if (!res?.error || neverSent(res.error)) unread.delete(key);
    if (!res?.error) return res;
    if (!here.current) {
      const f = classifyWrite(res.error, { noun: 'payment' });
      notify(`Payment of ${formatCurrency(amount)} from ${clientName || 'the client'} on ${invoice.invoice_number || 'an invoice'}: ${f.title}. ${f.maySaved
        ? `It may have been saved: check the invoice before recording it again. (${f.detail})` : f.detail}`, 'error', 0);
      return res;
    }
    if (!key || neverSent(res.error)) return res;
    const lost = classifyWrite(res.error, { noun: 'payment' }).maySaved;
    check(lost ? { error: res.error } : { quiet: true });
    return lost ? { checking: true } : res;
  };

  return { hold, pay, check: () => check({ error: hold?.error }) };
}
