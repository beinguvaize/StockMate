// What the Record payment sheet says about an unconfirmed earlier attempt.

import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/sync/money_actions.dart' show serverReason;
import 'package:mobile_app/core/utils/money.dart';
import 'package:mobile_app/features/invoices/data/client_bill_payment.dart';
import 'package:mobile_app/features/invoices/data/pending_bill_payments.dart';

String _list(List<PendingBillPayment> ps) =>
    ps.map((p) => '${Money.inr(p.amount)} (${p.method})').join(' and ');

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
      'This bill now shows ${Money.inr(c.paid)} paid of ${Money.inr(c.total)}.',
    ].join(' ');

/// Why the check could not be made. A read, so nothing was written by it.
String readFailureReason(Object e) {
  if (e is String) return e;
  return classifyFailure(e) == FailureKind.transport
      ? 'the server could not be reached.'
      : serverReason(e);
}
