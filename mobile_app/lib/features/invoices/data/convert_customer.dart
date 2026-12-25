import 'package:flutter/foundation.dart';
import 'package:mobile_app/core/database/sync_errors.dart';

/// Customers added for a GST invoice the server gave no answer about, by bill
/// and customer. The next try of that bill uses them again.
final _kept = <String, String>{};

/// "Issue GST invoice" for a bill with no customer: the customer is added
/// first, so the invoice can name them, then the invoice is asked for. The web
/// does the same (src/pages/sales/lib/convertCustomer.js).
///
///  * The server refuses the invoice: the customer just added is taken out.
///  * No answer: the invoice may have been made and name them, so they stay,
///    and the next try uses them again instead of adding a second one.
///  * The bill had its invoice already: the customer was not used, so taken out.
///
/// A customer the bill has already ([clientId]) is never touched. [add]
/// answers the new id, or null when they could not be added (the invoice is
/// asked for without them, as before). [onLeftBehind] is called when the
/// customer could not be taken out.
Future<Map<String, dynamic>> convertWithCustomer({
  required String saleId,
  required String? clientId,
  required String name,
  required String gstin,
  required Future<String?> Function() add,
  required Future<void> Function(String id) remove,
  required Future<Object?> Function(String? clientId) convert,
  required void Function(Object error) onLeftBehind,
}) async {
  final key = '$saleId|$name|$gstin';
  var id = clientId;
  String? added;
  if ((id == null || id.isEmpty) && gstin.isNotEmpty) {
    id = _kept[key];
    if (id == null) {
      try {
        added = await add();
      } catch (e) {
        debugPrint('[convert] client auto-create failed (non-fatal): $e');
      }
      id = added;
    }
  }

  Future<void> takeOut() async {
    if (added == null) return;
    try {
      await remove(added);
    } catch (e) {
      debugPrint('[convert] the client added for it could not be taken out: $e');
      onLeftBehind(e);
    }
  }

  final Object? result;
  try {
    result = await convert(id);
  } catch (e) {
    if (classifyFailure(e) == FailureKind.refused) {
      await takeOut();
    } else if (added != null) {
      _kept[key] = added;
    }
    rethrow;
  }
  final data = result is Map ? Map<String, dynamic>.from(result) : <String, dynamic>{};
  // One kept from an earlier try may be on that invoice, so only one added now.
  if (data['already_existed'] == true) await takeOut();
  _kept.remove(key);
  return data;
}
