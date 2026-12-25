import 'package:mobile_app/core/database/rpc_params.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/utils/ids.dart';
import 'package:mobile_app/features/cash_collection/data/open_collections.dart' show deletedSince;

/// What one Collect came to.
class CollectOutcome {
  const CollectOutcome({
    required this.id,
    required this.queued,
    required this.answer,
    required this.recorded,
    this.deleted = false,
  });

  /// The payment id that was sent (CP-…).
  final String id;

  /// Kept on this phone to send (offline, behind older jobs, or the reply was
  /// lost). It may already have saved; the resend carries the same id, so it
  /// counts once either way.
  final bool queued;

  /// What the server's answer means. Only meaningful when not [queued].
  final SettleAnswer answer;

  /// The money the books now hold for this Collect: what the server took in,
  /// 0 when it was not recorded, the amount itself while it is queued.
  final double recorded;

  /// Already recorded by an earlier try, and deleted from the books since.
  final bool deleted;
}

/// A client's payment in: ONE settle_client_payment call through the offline
/// queue, with the eight parameters production's function takes. The server
/// spreads it over the client's unpaid bills, oldest first, and writes the
/// client_payments row itself. The phone writes nothing else.
///
/// [payId] keeps the id across presses of the same payment, so a retry after
/// a lost reply is recognised by the server instead of paid twice. A refusal
/// is rethrown and the id is kept (nothing was claimed: the call rolled back).
Future<CollectOutcome> collectClientPayment(
  SyncService svc,
  ActionId payId, {
  required String tenantId,
  required String clientId,
  required double amount,
  required String date,
  required String method,
  String? notes,
  String? recordedBy,
}) async {
  final id = payId.forAction('$clientId|$amount|$method|$date|${notes ?? ''}');
  final resend = payId.sentBefore;
  payId.markSent();
  dynamic answer;
  final queued = await svc.rpcOnlineOrQueue(
    kSettleClientPayment,
    settleClientPaymentParams(
      id: id,
      tenantId: tenantId,
      clientId: clientId,
      amount: amount,
      date: date,
      method: method,
      notes: notes,
      recordedBy: recordedBy,
    ),
    onResult: (r) => answer = r,
  );
  final what = queued ? SettleAnswer.recorded : readSettleAnswer(answer, resend: resend);
  // Settled either way: recorded, queued with its id, or proved not recorded
  // (then the next try must draw a new id).
  payId.done();
  return CollectOutcome(
    id: id,
    queued: queued,
    answer: what,
    recorded: what == SettleAnswer.notRecorded || (what == SettleAnswer.alreadyRecorded && deletedSince(answer))
        ? 0
        : settleRecordedAmount(answer, amount),
    deleted: what == SettleAnswer.alreadyRecorded && deletedSince(answer),
  );
}
