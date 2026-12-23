// "Record payment" on a client's credit bill: one settle_client_payment call
// with this bill as p_bills, the call Collect payment and the web's Record
// payment make.
//
// The server writes the receipt, puts it on this bill first (then on the
// client's other open bills, oldest first; the rest stays as an advance),
// posts Cash & Bank and works out what the client owes. The phone used to
// insert the client_payments row itself, with nothing to say which bill it
// was for, so with an older bill open the money went on that one instead.
//
// Internet only, as it was. Nothing is queued.

import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/utils/ids.dart';
import 'package:mobile_app/features/clients_suppliers/data/collect_with_bills.dart';
import 'package:mobile_app/features/invoices/data/pending_bill_payments.dart';

/// Said when the server cannot take a payment for one named bill.
const String kBillPaymentNotOnServer =
    'The server cannot record a payment on one bill yet, so nothing was '
    'recorded. Use Collect payment on the client instead.';

const String kResendNotSent =
    'Could not reach the server. The earlier try may have been saved. Try '
    'again when you are online: the same payment cannot count twice.';

/// The key for "record this amount, this way, on this bill" on the other
/// route (settle_sale_payment), kept while that sheet is open.
String salePaymentKey(String saleId, double amount, String method) =>
    '$saleId|$amount|$method';

/// Thrown before anything is sent: an earlier payment on this bill is still
/// unconfirmed and this one is different, so the bill must be read first.
class UnconfirmedPaymentExists implements Exception {
  const UnconfirmedPaymentExists(this.pending);
  final List<PendingBillPayment> pending;
}

/// Records [amount] on the bill [saleId]. An attempt is saved in [store]
/// before it is sent and dropped only on a confirmed answer or a refusal, so
/// the same bill, amount and method resend the same id however the sheet was
/// left. [checked] holds the ids of unconfirmed attempts the person has been
/// shown the bill for; any other one of a different amount or method stops the
/// send with [UnconfirmedPaymentExists].
///
/// Throws a plain sentence when this money is certainly not in the books;
/// every server or network error is rethrown as it came, for the sheet to show
/// its real reason.
Future<SettleAnswer> recordOnClientBill(
  RpcCall rpc,
  PendingBillPayments store, {
  required String tenantId,
  required String clientId,
  required String saleId,
  required double amount,
  required String date,
  required String method,
  String? recordedBy,
  Set<String> checked = const {},
}) async {
  final pending = await store.forBill(saleId);
  PendingBillPayment? same;
  for (final p in pending) {
    if (p.sameAs(amount, method)) same = p;
  }
  if (same == null && pending.any((p) => !checked.contains(p.id))) {
    throw UnconfirmedPaymentExists(pending);
  }
  final resend = same != null;
  final attempt = same ??
      PendingBillPayment(
          id: newId('CP'),
          saleId: saleId,
          amount: amount,
          method: method,
          date: date);
  if (!resend) await store.add(attempt);
  final dynamic answer;
  try {
    answer = await sendClientCollection(
      rpc,
      id: attempt.id,
      tenantId: tenantId,
      clientId: clientId,
      amount: attempt.amount,
      date: attempt.date,
      method: method,
      recordedBy: recordedBy,
      bills: [saleId],
    );
  } on TickedBillsNotOnServer {
    await store.remove(attempt.id);
    throw kBillPaymentNotOnServer;
  } catch (e) {
    // A refusal wrote nothing. A first send that never left wrote nothing
    // either; a resend keeps the id, its earlier send may have landed.
    if (classifyFailure(e) == FailureKind.refused ||
        (!resend && requestNeverLeft(e))) {
      await store.remove(attempt.id);
    } else if (resend && requestNeverLeft(e)) {
      // "Nothing was changed" would be wrong: the earlier send may have.
      throw kResendNotSent;
    }
    rethrow;
  }
  await store.remove(attempt.id);
  final what = readSettleAnswer(answer, resend: resend);
  // The id belongs to some other payment: this money was not recorded.
  if (what == SettleAnswer.notRecorded) throw kSettleNotRecorded;
  return what;
}

/// What the server shows for a bill with unconfirmed attempts.
class BillPaymentCheck {
  const BillPaymentCheck({
    required this.paid,
    required this.total,
    required this.landed,
    required this.unconfirmed,
  });

  final double paid;
  final double total;

  /// Attempts whose receipt is on the server (now dropped from the store).
  final List<PendingBillPayment> landed;

  /// Attempts with no receipt yet: kept, a resend of one cannot count twice.
  final List<PendingBillPayment> unconfirmed;
}

/// Reads the bill, then looks each unconfirmed attempt's receipt up by id.
/// A read that fails is rethrown and nothing is dropped.
Future<BillPaymentCheck> checkPendingPayments(
  PendingBillPayments store,
  String saleId, {
  required Future<Map<String, dynamic>?> Function(String saleId) readBill,
  required Future<bool> Function(String paymentId) hasReceipt,
}) async {
  final pending = await store.forBill(saleId);
  final landed = <PendingBillPayment>[];
  final unconfirmed = <PendingBillPayment>[];
  for (final p in pending) {
    (await hasReceipt(p.id) ? landed : unconfirmed).add(p);
  }
  // Read after the receipts, so the figure includes any found above.
  final bill = await readBill(saleId);
  if (bill == null) throw 'This bill was not found on the server.';
  for (final p in landed) {
    await store.remove(p.id);
  }
  return BillPaymentCheck(
    paid: (bill['paidAmount'] as num?)?.toDouble() ?? 0,
    total: (bill['totalAmount'] as num?)?.toDouble() ?? 0,
    landed: landed,
    unconfirmed: unconfirmed,
  );
}
