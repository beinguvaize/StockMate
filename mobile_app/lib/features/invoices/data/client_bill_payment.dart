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
// settle_sale_payment (other bills) follows the same attempt rule here.
//
// Internet only, as it was. Nothing is queued.

import 'dart:convert';

import 'package:crypto/crypto.dart';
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

/// Thrown before anything is sent: an earlier payment on this bill is still
/// unconfirmed and this one is different, so the bill must be read first.
class UnconfirmedPaymentExists implements Exception {
  const UnconfirmedPaymentExists(this.pending);
  final List<PendingBillPayment> pending;
}

/// The one rule both routes follow. An attempt is saved in [store] before it
/// is sent and dropped only on a confirmed answer or a refusal, so the same
/// bill, route, amount and method resend the same id however the sheet was
/// left. [checked] holds the ids of unconfirmed attempts the person has been
/// shown the bill for; any other one that differs stops the send with
/// [UnconfirmedPaymentExists]. Both server functions record an id once.
///
/// Throws a plain sentence when this money is certainly not in the books;
/// every server or network error is rethrown as it came, for the sheet to show
/// its real reason.
Future<(SettleAnswer, dynamic)> _attempt(
  PendingBillPayments store, {
  required String route,
  required String saleId,
  required double amount,
  required String date,
  required String method,
  required Set<String> checked,
  required Future<dynamic> Function(PendingBillPayment attempt) send,
}) async {
  final pending = await store.forBill(saleId);
  PendingBillPayment? same;
  for (final p in pending) {
    if (p.sameAs(route, amount, method)) same = p;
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
          date: date,
          route: route);
  if (!resend) await store.add(attempt);
  final dynamic answer;
  try {
    answer = await send(attempt);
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
  return (what, answer);
}

/// A client's credit bill: settle_client_payment with this bill as p_bills.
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
  final (what, _) = await _attempt(
    store,
    route: PendingBillPayment.receiptRoute,
    saleId: saleId,
    amount: amount,
    date: date,
    method: method,
    checked: checked,
    send: (a) => sendClientCollection(
      rpc,
      id: a.id,
      tenantId: tenantId,
      clientId: clientId,
      amount: a.amount,
      date: a.date,
      method: a.method,
      recordedBy: recordedBy,
      bills: [saleId],
    ),
  );
  return what;
}

/// Any other bill with a sale (cash/UPI, walk-in): settle_sale_payment, which
/// records a p_op_id once (20270104, kept in 20270132). Answers the server's
/// word on the bill, with 'alreadyRecorded' on a resend it already had.
Future<Map<String, dynamic>?> recordOnSaleBill(
  PendingBillPayments store, {
  required String saleId,
  required double amount,
  required String date,
  required String method,
  required Future<Map<String, dynamic>?> Function(
          {required double amount,
          required String method,
          required String date,
          required String opId})
      settle,
  Set<String> checked = const {},
}) async {
  final (what, answer) = await _attempt(
    store,
    route: PendingBillPayment.saleRoute,
    saleId: saleId,
    amount: amount,
    date: date,
    method: method,
    checked: checked,
    send: (a) => settle(
        amount: a.amount, method: a.method, date: a.date, opId: a.id),
  );
  final map = answer is Map ? Map<String, dynamic>.from(answer) : null;
  return what == SettleAnswer.alreadyRecorded
      ? {...?map, 'alreadyRecorded': true}
      : map;
}

/// The id settle_sale_payment gives the receipt it writes for an op id
/// (20270132: 'CP-' || sale || '-' || substr(md5(tenant || ':' || op), 1, 10)).
String saleRouteReceiptId(String tenantId, String saleId, String opId) =>
    'CP-$saleId-${md5.convert(utf8.encode('$tenantId:$opId')).toString().substring(0, 10)}';

/// What the server shows for a bill with unconfirmed attempts.
class BillPaymentCheck {
  const BillPaymentCheck({
    required this.paid,
    required this.total,
    required this.landed,
    required this.unconfirmed,
    this.cannotTell = const [],
  });

  final double paid;
  final double total;

  /// Attempts whose receipt is on the server (now dropped from the store).
  final List<PendingBillPayment> landed;

  /// Attempts with no receipt yet: kept, a resend of one cannot count twice.
  final List<PendingBillPayment> unconfirmed;

  /// Kept too: the payment writes no receipt to look for (a walk-in bill).
  final List<PendingBillPayment> cannotTell;
}

/// Reads the bill, then looks each unconfirmed attempt's receipt up.
/// [hasReceipt] answers null when there is none to look for. A read that
/// fails is rethrown and nothing is dropped.
Future<BillPaymentCheck> checkPendingPayments(
  PendingBillPayments store,
  String saleId, {
  required Future<Map<String, dynamic>?> Function(String saleId) readBill,
  required Future<bool?> Function(
          PendingBillPayment p, Map<String, dynamic> bill)
      hasReceipt,
}) async {
  final pending = await store.forBill(saleId);
  Future<Map<String, dynamic>> read() async =>
      await readBill(saleId) ??
      (throw 'This bill was not found on the server.');
  var bill = await read();
  final landed = <PendingBillPayment>[];
  final unconfirmed = <PendingBillPayment>[];
  final cannotTell = <PendingBillPayment>[];
  for (final p in pending) {
    final found = await hasReceipt(p, bill);
    (found == null ? cannotTell : found ? landed : unconfirmed).add(p);
  }
  // Read again so the figure includes a receipt found above.
  if (landed.isNotEmpty) bill = await read();
  for (final p in landed) {
    await store.remove(p.id);
  }
  return BillPaymentCheck(
    paid: (bill['paidAmount'] as num?)?.toDouble() ?? 0,
    total: (bill['totalAmount'] as num?)?.toDouble() ?? 0,
    landed: landed,
    unconfirmed: unconfirmed,
    cannotTell: cannotTell,
  );
}
