// What the Record payment sheet says about an unconfirmed earlier attempt.

import 'package:intl/intl.dart';
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/sync/money_actions.dart' show serverReason;
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/invoices/data/client_bill_payment.dart';
import 'package:mobile_app/features/invoices/data/pending_bill_payments.dart';

/// "22 Dec": the date the attempt carries (it is resent with that date).
String _day(PendingBillPayment p) {
  final d = DateTime.tryParse(p.date);
  return d == null ? p.date : DateFormat('d MMM').format(d);
}

String _list(List<PendingBillPayment> ps) => ps
    .map((p) => '${Money.inr(p.amount)} (${p.method}) from ${_day(p)}')
    .join(' and ');

String _figures(BillPaymentCheck c) =>
    'This bill now shows ${Money.inr(c.paid)} paid of ${Money.inr(c.total)}.';

List<PendingBillPayment> _young(BillPaymentCheck c) =>
    [for (final p in c.cannotTell) if (!c.choose.contains(p)) p];

String _how(PendingBillPayment p) =>
    p.method == 'UPI' ? 'UPI' : p.method.toLowerCase();

String resendLabel(PendingBillPayment p) =>
    'Resend the ${Money.inr(p.amount)} ${_how(p)} from ${_day(p)} '
    '(safe: counted once)';

const kNewPaymentLabel = 'This is a new payment today';

const kNotReadBackNote =
    'Sent. Could not read the bill to confirm: check the bill before taking '
    'more.';

/// After "This is a new payment today". [c] is the bill as last read.
String newPaymentNote(PendingBillPayment p, BillPaymentCheck? c) => [
      'If this is the same ${Money.inr(p.amount)} as on ${_day(p)}, it will be '
          'counted twice.',
      if (c != null)
        'This bill shows ${Money.inr(c.paid)} paid of ${Money.inr(c.total)}.',
      'Slide to record ${Money.inr(p.amount)} as a new payment today.',
    ].join(' ');

String billChangedNote(PendingBillPayment p, BillPaymentCheck? c) => [
      'The ${Money.inr(p.amount)} was sent, but this bill does not show exactly '
          'that much more: it changed on another device, or less was taken.',
      if (c != null)
        'It now shows ${Money.inr(c.paid)} paid, '
            '${Money.inr((c.total - c.paid).clamp(0, double.infinity))} left.',
      'Check before taking more.',
    ].join(' ');

/// After "already recorded": [c] is null when the bill could not be read.
String alreadySavedNote(PendingBillPayment p, BillPaymentCheck? c) => [
      'The ${Money.inr(p.amount)} ${_how(p)} payment from '
          '${_day(p)} was already saved.',
      if (c != null) _figures(c),
      if (c == null || c.total - c.paid > 0.005)
        'If you have received another ${Money.inr(p.amount)}, slide again to '
            'record it.',
    ].join(' ');

/// The server took less than was sent.
String notFullyRecordedNote(
        PendingBillPayment p, double recorded, BillPaymentCheck? c) =>
    [
      recorded <= 0.005
          ? 'Nothing was recorded: ${Money.inr(p.amount)} was not added.'
          : 'Only ${Money.inr(recorded)} of ${Money.inr(p.amount)} was '
              'recorded; ${Money.inr(p.amount - recorded)} was not.',
      if (c != null) _figures(c),
    ].join(' ');

String earlierPaymentNote(List<PendingBillPayment> ps) =>
    'The last payment of ${_list(ps)} may have been saved. Checking…';

/// The words for every attempt a bill check is clearing. Empty when none.
String clearedNote(BillPaymentCheck c) => [
      if (c.landed.isNotEmpty)
        'The earlier payment of ${_list(c.landed)} was saved.',
      if (c.dropped.isNotEmpty)
        'The payment of ${_list(c.dropped)} did not reach the server, so it has '
            'not been recorded.',
      if (c.expired.isNotEmpty)
        'The payment of ${_list(c.expired)} is over 30 days old and is no '
            'longer held. Check it is on the bill before recording it again.',
    ].join(' ');

/// "Record another" question for a payment just said to be saved.
String repeatQuestion(double amount, String method, DateTime at,
    {DateTime? now}) {
  final how = method == 'UPI' ? 'UPI' : method.toLowerCase();
  return '${Money.inr(amount)} $how was already saved on this bill '
      '${_when(at, now ?? DateTime.now())}. '
      'Record another ${Money.inr(amount)} $how?';
}

/// "a moment ago", "today at 3:40 pm", "yesterday at 3:40 pm".
String _when(DateTime at, DateTime now) {
  // The phone's clock was set back since: no time can be named.
  if (at.isAfter(now)) return 'earlier';
  if (now.difference(at) < const Duration(minutes: 10)) return 'a moment ago';
  final time = DateFormat('h:mm a').format(at).toLowerCase();
  final days = DateTime.utc(now.year, now.month, now.day)
      .difference(DateTime.utc(at.year, at.month, at.day))
      .inDays;
  final day = days == 0
      ? 'today'
      : days == 1
          ? 'yesterday'
          : 'on ${DateFormat('d MMM').format(at)}';
  return '$day at $time';
}

String billCheckNote(BillPaymentCheck c) => [
      if (c.unconfirmed.isNotEmpty)
        'The last payment of ${_list(c.unconfirmed)} is not showing as saved '
            'yet. Recording the same amount the same way sends that payment '
            'again, so it cannot count twice.',
      if (_young(c).isNotEmpty)
        'The last payment of ${_list(_young(c))} may or may not be in the '
            'figure below. Recording the same amount the same way sends that '
            'payment again, so it cannot count twice.',
      if (c.choose.isNotEmpty)
        'The payment of ${_list(c.choose)} may or may not be in the figure '
            'below. Choose below before recording the same amount.',
      _figures(c),
    ].join(' ');

/// Why the check could not be made. A read, so nothing was written by it.
String readFailureReason(Object e) {
  if (e is String) return e;
  return classifyFailure(e) == FailureKind.transport
      ? 'the server could not be reached.'
      : serverReason(e);
}
