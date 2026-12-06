// Collect payment with bills ticked: one settle_client_payment call with the
// ticked bills (p_bills, server 20270132_collections_are_receipts).
//
// The server writes ONE receipt for the whole amount. The replay fills the
// ticked bills first, in tick order, each up to what it owes; the rest goes
// on the client's open bills oldest first, then becomes an advance. The phone
// writes no invoice, no sale and no payment row. (It used to raise
// invoices.paid_amount and sales."paidAmount" itself and insert a receipt for
// the rest: two figures worked out on the phone, and a collection split in
// pieces the web could not edit as one.)
//
// p_id is the resend guard: one id per Collect sheet, kept across Try again,
// retired only on a confirmed answer.
//
// A server without p_bills cannot find the function by these names and
// refuses with PGRST202 before running anything, so nothing is written and
// the id is not claimed. That refusal is turned into
// [TickedBillsNotOnServer]: the ticked collection is held with a plain reason.
// It is never re-sent without the bills, which would quietly put the money
// on the oldest bills instead of the ones the person ticked. No separate
// probe call: the refusal itself is the answer, it is certain, and it costs
// nothing when the server has the rule.
//
// Internet only, as the untargeted Collect on this screen has always been.
// Nothing is queued.

import 'package:mobile_app/core/database/rpc_params.dart';
import 'package:mobile_app/core/sync/money_actions.dart' show isMissingFunction;

/// Shown when the server does not take ticked bills yet.
const String kTickedBillsNotOnServer =
    'Ticking bills is not on the server yet, so nothing was recorded. '
    'Untick the bills to collect against the oldest bills first.';

/// The server refused the ticked collection because it has no p_bills.
class TickedBillsNotOnServer implements Exception {
  const TickedBillsNotOnServer();
  @override
  String toString() => kTickedBillsNotOnServer;
}

/// The ticked ids as the server takes them: in tick order, blanks and
/// repeats left out. List rows already carry what the server accepts: an
/// invoice id, or 'SALE:' + sale id for a bill with no invoice.
List<String> billsForServer(Iterable<String> tickedInOrder) {
  final out = <String>[];
  for (final raw in tickedInOrder) {
    final id = raw.trim();
    if (id.isEmpty || out.contains(id)) continue;
    out.add(id);
  }
  return out;
}

/// The settle_client_payment call itself. Tests hand in a fake.
typedef RpcCall = Future<dynamic> Function(String name, Map<String, dynamic> params);

/// Sends one collection. With [bills], p_bills goes too; a server without it
/// becomes [TickedBillsNotOnServer]. Every other failure is rethrown as it
/// came, for the screen's error card to classify (refused: the server's
/// sentence; unclear: may have saved).
Future<dynamic> sendClientCollection(
  RpcCall rpc, {
  required String id,
  required String tenantId,
  required String clientId,
  required double amount,
  required String date,
  required String method,
  String? notes,
  String? recordedBy,
  List<String> bills = const [],
}) async {
  final params = settleClientPaymentParams(
    id: id,
    tenantId: tenantId,
    clientId: clientId,
    amount: amount,
    date: date,
    method: method,
    notes: notes,
    recordedBy: recordedBy,
    bills: bills,
  );
  try {
    return await rpc(kSettleClientPayment, params);
  } catch (e) {
    if (params.containsKey('p_bills') && isMissingFunction(e)) {
      throw const TickedBillsNotOnServer();
    }
    rethrow;
  }
}
