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
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/sync/money_actions.dart' show serverReason;
import 'package:mobile_app/core/utils/ids.dart';
import 'package:mobile_app/features/clients_suppliers/data/collect_with_bills.dart';
import 'package:mobile_app/features/invoices/data/bill_payment_notes.dart'
    show clearedNote, newPaymentNote;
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

/// The server already had this attempt: the earlier send landed. Nothing new
/// was added, and the id is cleared, so the next press is a new payment.
class PaymentAlreadySaved implements Exception {
  const PaymentAlreadySaved(this.attempt);
  final PendingBillPayment attempt;
}

/// The server recorded less than was sent (nothing, on a bill already paid).
class PaymentNotFullyRecorded implements Exception {
  const PaymentNotFullyRecorded(this.attempt, this.recorded);
  final PendingBillPayment attempt;
  final double recorded;
}

/// One Record payment sheet, from opening to closing.
class SheetSession {
  SheetSession({Set<String>? checked, Set<String>? sent, this.resend})
      : checked = checked ?? <String>{},
        sent = sent ?? <String>{};

  /// The person answered "record another" for the send being made.
  bool another = false;

  /// Attempts the person has been shown the bill for.
  final Set<String> checked;

  /// Attempts sent from this sheet.
  final Set<String> sent;

  /// An old attempt the person has just chosen to send again.
  String? resend;
}

/// True when [p] is too old to be resent unless the person says so.
bool isStaleAttempt(
        PendingBillPayments store, PendingBillPayment p, Set<String> sent) =>
    !sent.contains(p.id) &&
    store.clock().difference(p.savedAt) > PendingBillPayment.freshFor;

/// The server accepted a walk-in payment but the bill does not read as the
/// paid figure before plus what was sent, so it is not called fully recorded.
class PaymentBillChanged implements Exception {
  const PaymentBillChanged(this.attempt);
  final PendingBillPayment attempt;
}

/// A walk-in payment was accepted but the bill could not be read to confirm
/// it. The attempt is kept as unconfirmed.
class PaymentNotReadBack implements Exception {
  const PaymentNotReadBack(this.attempt);
  final PendingBillPayment attempt;
}

/// Thrown before anything is sent: this amount and method on this bill was
/// just said to be saved, so the person is asked whether there is another.
class RepeatOfSaved implements Exception {
  const RepeatOfSaved(this.amount, this.method, this.at);
  final double amount;
  final String method;

  /// When it was said to be saved.
  final DateTime at;
}

/// Why no payment can be recorded on this sale row, or null.
String? billClosedReason(Map<String, dynamic>? sale) {
  if (sale == null) return null;
  final status = '${sale['paymentStatus'] ?? ''}'.toUpperCase();
  return sale['voided_at'] != null ||
          sale['deleted_at'] != null ||
          status == 'VOIDED'
      ? 'This bill was voided or deleted, so a payment cannot be recorded on it.'
      : null;
}

/// The one rule both routes follow. An attempt is saved in [store] before it
/// is sent and dropped only on a confirmed answer or a refused first send, so the same
/// bill, route, amount and method resend the same id however the sheet was
/// left, for as long as [isStaleAttempt] is false (or the person chose it). Any
/// unconfirmed attempt that differs and is not in [SheetSession.checked], or a
/// stale one of the same kind not chosen, stops the send with
/// [UnconfirmedPaymentExists]. Both server functions record an id once.
///
/// Throws a plain sentence when this money is certainly not in the books;
/// every server or network error is rethrown as it came, for the sheet to show
/// its real reason.
Future<(SettleAnswer, dynamic, PendingBillPayment)> _attempt(
  PendingBillPayments store, {
  required String tenantId,
  required String route,
  required String saleId,
  required double amount,
  required String date,
  required String method,
  required SheetSession sheet,
  required Future<dynamic> Function(PendingBillPayment attempt) send,
}) async {
  final pending = await store.forBill(tenantId, saleId);
  PendingBillPayment? same;
  for (final p in pending) {
    if (sheet.resend != null) {
      if (p.id == sheet.resend) same = p;
    } else if (p.sameAs(route, amount, method)) {
      if (isStaleAttempt(store, p, sheet.sent)) {
        throw UnconfirmedPaymentExists(pending);
      }
      same = p;
    }
  }
  if (same == null && pending.any((p) => !sheet.checked.contains(p.id))) {
    throw UnconfirmedPaymentExists(pending);
  }
  final resend = same != null;
  // A resend of a held attempt is counted once; only a new payment is asked.
  if (!resend) {
    final said = store.saidSavedAt(tenantId, saleId, amount, method);
    if (sheet.another) {
      await store.answeredAnother(tenantId, saleId, amount, method);
    } else if (said != null) {
      throw RepeatOfSaved(amount, method, said);
    }
  }
  final attempt = same ??
      PendingBillPayment(
          id: newId('CP'),
          tenantId: tenantId,
          savedAt: store.clock(),
          saleId: saleId,
          amount: amount,
          method: method,
          date: date,
          route: route);
  if (!resend) await store.add(attempt);
  sheet.sent.add(attempt.id);
  sheet.resend = null;
  final dynamic answer;
  try {
    answer = await send(attempt);
  } on TickedBillsNotOnServer {
    if (!resend) await store.forget(attempt.id);
    throw kBillPaymentNotOnServer;
  } catch (e) {
    // On a first send, a refusal or a request that never left wrote nothing.
    // On a resend neither says anything about the earlier send, so the id is
    // kept; the receipt check is what drops it.
    final refused = classifyFailure(e) == FailureKind.refused;
    if (!resend) {
      if (refused || requestNeverLeft(e)) await store.forget(attempt.id);
      rethrow;
    }
    // "Nothing was changed" would be wrong for a resend.
    if (requestNeverLeft(e)) throw kResendNotSent;
    if (refused) {
      throw '${serverReason(e)} The earlier try may have been saved; it is '
          'still held, so sending it again cannot count twice.';
    }
    rethrow;
  }
  await store.forget(attempt.id);
  final what = readSettleAnswer(answer, resend: resend);
  // The id belongs to some other payment: this money was not recorded.
  if (what == SettleAnswer.notRecorded) throw kSettleNotRecorded;
  return (what, answer, attempt);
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
  SheetSession? sheet,
  void Function(dynamic answer)? onAnswer,
}) async {
  final (what, answer, attempt) = await _attempt(
    store,
    tenantId: tenantId,
    route: PendingBillPayment.receiptRoute,
    saleId: saleId,
    amount: amount,
    date: date,
    method: method,
    sheet: sheet ?? SheetSession(),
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
  if (what == SettleAnswer.alreadyRecorded) {
    store.saidSaved(tenantId, saleId, attempt.amount, attempt.method);
    throw PaymentAlreadySaved(attempt);
  }
  onAnswer?.call(answer);
  return what;
}

/// How much of a settle_client_payment answer went on [saleId], or null when
/// the answer does not say.
double? amountOnBill(dynamic answer, String saleId) {
  if (answer is! Map || answer['on_bills'] is! List) return null;
  var sum = 0.0;
  for (final e in answer['on_bills'] as List) {
    if (e is Map && e['sale_id'] == saleId) {
      sum += (e['amount'] as num?)?.toDouble() ?? 0;
    }
  }
  return sum;
}

/// Any other bill with a sale (cash/UPI, walk-in): settle_sale_payment, which
/// records a p_op_id once (20270104, kept in 20270132). Answers the server's
/// word on the bill. A resend it already had is [PaymentAlreadySaved]; less
/// recorded than sent is [PaymentNotFullyRecorded]. A walk-in answer has no
/// 'recorded': the bill is read again ([readPaid]) and unless it shows exactly
/// [paidBefore] plus the amount, it is [PaymentBillChanged].
Future<Map<String, dynamic>?> recordOnSaleBill(
  PendingBillPayments store, {
  required String tenantId,
  required String saleId,
  double? paidBefore,
  Future<double?> Function()? readPaid,
  required double amount,
  required String date,
  required String method,
  required Future<Map<String, dynamic>?> Function(
          {required double amount,
          required String method,
          required String date,
          required String opId})
      settle,
  SheetSession? sheet,
}) async {
  final (what, answer, attempt) = await _attempt(
    store,
    tenantId: tenantId,
    route: PendingBillPayment.saleRoute,
    saleId: saleId,
    amount: amount,
    date: date,
    method: method,
    sheet: sheet ?? SheetSession(),
    send: (a) => settle(
        amount: a.amount, method: a.method, date: a.date, opId: a.id),
  );
  final map = answer is Map ? Map<String, dynamic>.from(answer) : null;
  final recorded = (map?['recorded'] as num?)?.toDouble();
  if (recorded != null && recorded < attempt.amount - 0.005) {
    throw PaymentNotFullyRecorded(attempt, recorded < 0 ? 0 : recorded);
  }
  if (what == SettleAnswer.alreadyRecorded) {
    store.saidSaved(tenantId, saleId, attempt.amount, attempt.method);
    throw PaymentAlreadySaved(attempt);
  }
  if (recorded == null && paidBefore != null && readPaid != null) {
    double? now;
    try {
      now = await readPaid();
    } catch (e) {
      debugPrint('[record payment] could not re-read the bill: $e');
    }
    if (now == null) {
      await store.add(attempt);
      throw PaymentNotReadBack(attempt);
    }
    if ((now - paidBefore - attempt.amount).abs() > 0.005) {
      throw PaymentBillChanged(attempt);
    }
  }
  return map;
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
    this.dropped = const [],
    this.choose = const [],
    this.expired = const [],
    this.store,
  });

  final double paid;
  final double total;

  /// Attempts whose receipt is on the server.
  final List<PendingBillPayment> landed;

  /// Attempts with no receipt yet: kept, a resend of one cannot count twice.
  final List<PendingBillPayment> unconfirmed;

  /// Kept too: the payment writes no receipt to look for (a walk-in bill).
  final List<PendingBillPayment> cannotTell;

  /// Old attempts with no receipt: they did not land.
  final List<PendingBillPayment> dropped;

  /// Over 30 days old with no receipt to look for.
  final List<PendingBillPayment> expired;

  final PendingBillPayments? store;

  /// Forgets [landed], [dropped] and [expired]. Private: only [takeCleared],
  /// which also says so.
  void _release() {
    for (final p in [...landed, ...dropped, ...expired]) {
      store?.forget(p.id);
    }
    for (final p in landed) {
      store?.saidSaved(p.tenantId, p.saleId, p.amount, p.method);
    }
  }

  /// Old ones among [cannotTell]: the person says whether to resend.
  final List<PendingBillPayment> choose;
}

/// The only way a bill check forgets attempts: it also returns the words for
/// every one of them, to be shown in the same frame. Empty when none.
String takeCleared(BillPaymentCheck c) {
  c._release();
  return clearedNote(c);
}

/// "This is a new payment today": forgets the old attempt and says so.
String takeAsNewPayment(PendingBillPayments store, PendingBillPayment p,
    BillPaymentCheck? bill) {
  store.forget(p.id);
  return newPaymentNote(p, bill);
}

/// Reads the bill, then looks each unconfirmed attempt's receipt up.
/// [hasReceipt] answers null when there is none to look for. A read that
/// fails is rethrown. Nothing is forgotten here: that happens when the sheet
/// shows it (takeCleared).
Future<BillPaymentCheck> checkPendingPayments(
  PendingBillPayments store,
  String saleId, {
  Set<String> session = const {},
  required Future<Map<String, dynamic>?> Function(String saleId) readBill,
  required Future<bool?> Function(
          PendingBillPayment p, Map<String, dynamic> bill)
      hasReceipt,
}) async {
  Future<Map<String, dynamic>> read() async =>
      await readBill(saleId) ??
      (throw 'This bill was not found on the server.');
  var bill = await read();
  // The shop is the bill's own, as when the attempt was saved.
  final pending =
      await store.forBill('${bill['tenant_id'] ?? ''}', saleId);
  final landed = <PendingBillPayment>[];
  final unconfirmed = <PendingBillPayment>[];
  final cannotTell = <PendingBillPayment>[];
  final dropped = <PendingBillPayment>[];
  final choose = <PendingBillPayment>[];
  final expired = <PendingBillPayment>[];
  for (final p in pending) {
    final found = await hasReceipt(p, bill);
    final stale = isStaleAttempt(store, p, session);
    final over = !session.contains(p.id) &&
        store.clock().difference(p.savedAt) > PendingBillPayments.keepFor;
    if (found == null && over) {
      expired.add(p);
    } else if (found == null) {
      cannotTell.add(p);
      if (stale) choose.add(p);
    } else if (found) {
      landed.add(p);
    } else {
      (stale ? dropped : unconfirmed).add(p);
    }
  }
  // Read again so the figure includes a receipt found above.
  if (landed.isNotEmpty) bill = await read();
  return BillPaymentCheck(
    paid: (bill['paidAmount'] as num?)?.toDouble() ?? 0,
    total: (bill['totalAmount'] as num?)?.toDouble() ?? 0,
    landed: landed,
    unconfirmed: unconfirmed,
    cannotTell: cannotTell,
    dropped: dropped,
    choose: choose,
    expired: expired,
    store: store,
  );
}
