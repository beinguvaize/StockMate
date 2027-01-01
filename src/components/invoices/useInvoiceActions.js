import { useCallback } from 'react';
import { supabase } from '../../lib/supabase';
import { sendPaymentReminder } from '../../lib/reminders';
import { formatCurrency } from '../../lib/utils';
import { billShortfall, clientShortfall } from '../../lib/paymentShortfall';
import { classifyWrite, withStatus } from '../../lib/serverReach';
import { takeRepeat } from '../../lib/invoicePayment';
import { RECORD_AGAIN, bookedText } from '../../lib/clientPaymentCheck';
import { clientPaymentWay } from '../../lib/paidWay';

/**
 * The Invoices page's own actions, shared by the list and the detail page so
 * both run exactly one copy.
 *
 * recordPayment sends the payment, full or part, as ONE call to the server's
 * payment function (useSales.recordInvoicePayment -> lib/invoicePayment): a
 * receipt on the bill, the bill's and invoice's paid amounts, the client's
 * balance and the cash book, all written by the server. It used to write the
 * invoice row directly, which posted nothing to the books. The server's
 * refusal is returned in its own words, so the dialog shows it.
 */
export function useInvoiceActions({ recordInvoicePayment, enqueueIrn, refetch, businessProfile, notify }) {
  const say = useCallback((msg, ...how) => notify?.(msg, ...how), [notify]);

  const recordPayment = useCallback(async (inv, amt) => {
    const res = await recordInvoicePayment(inv, amt);
    if (res?.error) return { error: res.error };
    const where = inv.invoice_number || 'the invoice';
    const before = takeRepeat(inv.id);
    if (before?.oneOf) {
      say(`One of the payments sent (${before.oneOf.map((a) => formatCurrency(a)).join(' or ')}) is on ${where}, and the server cannot say which. Look at what is paid before recording again.`, 'info', 0);
      return { ok: true, repeat: true };
    }
    if (before) {
      const way = before.deleted ? null : before.walkIn ? before.way : await clientPaymentWay(before.id);
      say(`The earlier payment of ${formatCurrency(before.amount)} had already been saved${before.deleted ? ' and has been deleted since' : ''}, nothing more was recorded on ${where}. ${before.deleted ? 'If it is still needed, record it again now.' : `${RECORD_AGAIN}${bookedText(way)}`}`, 'info', 0);
      return { ok: true, repeat: true };
    }
    // Less than typed went on this bill: said in full, and it stays until closed.
    const short = Array.isArray(res?.answer?.on_bills) || (res?.answer?.duplicate && !res.answer.sale_id)
      ? clientShortfall(res.answer, amt, inv.sale_id, where)
      : billShortfall(res?.answer, amt, { paid: inv.paid_amount, total: inv.grand_total });
    if (short) say(short, 'error', 0);
    else say(res?.queued
      ? `Payment of ${formatCurrency(amt)} saved on ${where}. It goes to the server with the next sync.`
      : `Payment of ${formatCurrency(amt)} recorded on ${where}`, 'success');
    return { ok: true, queued: !!res?.queued };
  }, [recordInvoicePayment, say]);

  // Delivery flag on or off: the same update as before; a refusal is shown.
  const toggleDelivery = useCallback(async (inv) => {
    const newRequired = !inv.delivery_required;
    const { error } = withStatus(await supabase.from('invoices')
      .update({ delivery_required: newRequired, delivery_status: newRequired ? 'PENDING' : null })
      .eq('id', inv.id));
    if (error) {
      const f = classifyWrite(error, { noun: 'delivery change' });
      say(f.maySaved
        ? `${f.title}. It may have been saved; the list is read again, check it before changing it again. (${f.detail})`
        : `${f.title}: ${f.detail}`, 'error');
    }
    refetch?.();
    return error ? { error } : { ok: true };
  }, [refetch, say]);

  const remind = useCallback(async (inv, cli) => {
    say('Sending reminder…', 'info');
    const { ok, error, channel } = await sendPaymentReminder(inv, cli, businessProfile);
    say(ok ? `Reminder sent via ${channel || 'message'}` : `Reminder failed: ${error}`, ok ? 'success' : 'error');
  }, [businessProfile, say]);

  const generateIrn = useCallback(async (inv) => {
    const r = await enqueueIrn(inv.id);
    if (r?.error) { say(`Enqueue failed: ${r.error.message}`, 'error'); return r; }
    say(r?.already_existed ? 'Already queued' : 'IRN request queued', 'success');
    refetch?.();
    return r;
  }, [enqueueIrn, refetch, say]);

  return { recordPayment, toggleDelivery, remind, generateIrn };
}

export default useInvoiceActions;
