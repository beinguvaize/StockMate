// A payment taken from a client whose answer never came.
//
// The server counts one payment number (p_id) once, so a payment sent again
// must go with the number, the amount and the date of its FIRST try. The number
// used to live in the open screen's memory: closing the screen, collecting from
// somebody else in between, changing the amount or passing midnight lost it, and
// the next press was a second payment. A real second payment of the same amount
// was taken for the first one.
//
// So every collection is written down on the phone before it is sent, by client,
// and goes only on a clear answer: recorded, already recorded, or refused. While
// one is open for a client, the person says whether the next press is the same
// payment or another one. Nothing here decides that.
//
// Kept with the unconfirmed payments of a bill (pending_bill_payments.dart).

import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/database/sync_service.dart' show BillNotSentException;
import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:mobile_app/core/utils/ids.dart';
import 'package:mobile_app/features/clients_suppliers/data/collect_with_bills.dart'
    show TickedBillsNotOnServer;
import 'package:mobile_app/features/invoices/data/pending_bill_payments.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

PendingBillPayments get _store => PendingBillPayments.instance;

// Never a bill's id, so no bill's sheet finds it.
String _slot(String clientId) => 'client:$clientId';

/// The payments of this client the server has not answered, the oldest first.
Future<List<PendingBillPayment>> openCollections(String tenantId, String clientId) =>
    _store.forBill(tenantId, _slot(clientId));

/// The one to ask about: the open payment that looks like what is on the screen
/// now, else the oldest. Null when none is open.
PendingBillPayment? openToAsk(List<PendingBillPayment> open, double amount, String method) {
  for (final p in open) {
    if (p.sameAs(PendingBillPayment.collectionRoute, amount, method)) return p;
  }
  return open.isEmpty ? null : open.first;
}

/// A payment that has not been sent yet, with a number of its own.
PendingBillPayment newCollection({
  required String tenantId,
  required String clientId,
  required double amount,
  required String method,
  required String date,
  String? notes,
  List<String> bills = const [],
}) =>
    PendingBillPayment(
        id: newId('CP'),
        tenantId: tenantId,
        saleId: _slot(clientId),
        savedAt: _store.clock(),
        amount: amount,
        method: method,
        date: date,
        route: PendingBillPayment.collectionRoute,
        notes: notes,
        bills: bills);

/// Sends [p], written down first. [again]: it was sent before. The number goes
/// on any answer, and on a failure only when that proves [p] is not in the books.
Future<T> sendCollection<T>(PendingBillPayment p,
    {required bool again, required Future<T> Function() send}) async {
  assert(p.route == PendingBillPayment.collectionRoute);
  if (!again) await _store.add(p);
  final T answer;
  try {
    answer = await send();
  } catch (e) {
    if (provesNotRecorded(e, again: again)) await _store.forget(p.id);
    rethrow;
  }
  await _store.forget(p.id);
  return answer;
}

/// Receipts read from the server: an open payment among them is recorded.
Future<void> foundInBooks(Iterable<String> receiptIds,
    {required String tenantId, required String clientId}) async {
  final ids = receiptIds.toSet();
  for (final p in await openCollections(tenantId, clientId)) {
    if (ids.contains(p.id)) await _store.forget(p.id);
  }
}

/// Whether [e] proves the payment is not in the books. For a first try: it never
/// left, or it was refused. For a payment sent [again] only the function's own
/// refusal does (settle_client_payment looks for the number before it refuses
/// anything but the caller): no internet or a busy server now says nothing about
/// the first try.
bool provesNotRecorded(Object e, {required bool again}) {
  if (!again) {
    return e is BillNotSentException ||
        e is TickedBillsNotOnServer ||
        classifyError(e).outcome != ErrorOutcome.mayHaveSaved;
  }
  if (e is! PostgrestException || classifyFailure(e) != FailureKind.refused) return false;
  final code = e.code ?? '';
  return (code == 'P0001' || code == '22023') &&
      !e.message.toLowerCase().contains('access denied');
}

/// The server had this number already, and the payment has been deleted since:
/// nothing of it is in the books now. (It names the receipt while there is one.)
bool deletedSince(dynamic answer) =>
    answer is Map && answer['duplicate'] == true && answer['payment_id'] == null;

const kSettleDeletedSince =
    'The earlier try was saved, and that payment has been deleted since. Nothing was added.';
