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

/// After "already recorded": [c] is null when the bill could not be read.
String alreadySavedNote(PendingBillPayment p, BillPaymentCheck? c) => [
      'The ${Money.inr(p.amount)} ${p.method.toLowerCase()} payment from '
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

String billCheckNote(BillPaymentCheck c) => [
      if (c.landed.isNotEmpty)
        'The earlier payment of ${_list(c.landed)} was saved.',
      if (c.unconfirmed.isNotEmpty)
        'The last payment of ${_list(c.unconfirmed)} is not showing as saved '
            'yet. Recording the same amount the same way sends that payment '
            'again, so it cannot count twice.',
      if (c.cannotTell.isNotEmpty)
        'The last payment of ${_list(c.cannotTell)} may or may not be in the '
            'figure below. Recording the same amount the same way sends that '
            'payment again, so it cannot count twice.',
      _figures(c),
    ].join(' ');

/// Why the check could not be made. A read, so nothing was written by it.
String readFailureReason(Object e) {
  if (e is String) return e;
  return classifyFailure(e) == FailureKind.transport
      ? 'the server could not be reached.'
      : serverReason(e);
}
