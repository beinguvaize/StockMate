import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

/// What a read of one customer by id says. [unknown]: it could not be read.
enum ClientRow { listed, deleted, absent, unknown }

/// The id a new customer has over every try of one bill, by bill and customer.
final _kept = <String, _Kept>{};

class _Kept {
  _Kept(this.id);
  final String id;
  bool added = false; // sent to the server
  bool sure = false; // the server said that they are there
  int tries = 0;
}

/// How long a try waits for the read that says whether the last try's
/// customer was deleted.
const _lookFor = Duration(seconds: 3);

/// The server before 20270284: it does not add the customer itself, so the new
/// id is unknown to it.
bool _customerNotThere(Object? e) =>
    e is PostgrestException &&
    e.code == '23503' &&
    e.message.contains('invoices_client_id_fkey');

/// "Issue GST invoice" for a bill with no customer. The server adds the
/// customer together with the invoice (20270284): it is sent the id they will
/// have, and a refusal leaves nobody behind.
///
/// A server without that says the id is not there. Then the customer is added
/// first and the invoice asked for again. If that is refused the customer
/// stays and the screen says so: only the server could take them out safely,
/// as a bill may have been made for them meanwhile.
///
/// One bill and customer keep one id over every try, so a lost answer never
/// adds a second one.
///
/// A customer the bill has already ([clientId]) goes as they are. [look] reads
/// one customer. [onLeftBehind]: the customer is there and not on an invoice;
/// not sure: adding them got no answer, and it could not be read either. A
/// refusal does not wait for that read; it is told later, and not at all when
/// another try has begun meanwhile.
Future<Map<String, dynamic>> convertWithCustomer({
  required String saleId,
  required String? clientId,
  required String name,
  required String gstin,
  required String Function() makeId,
  required Future<ClientRow> Function(String id) look,
  required Future<void> Function(String id) add,
  required Future<Object?> Function(String? clientId) convert,
  required void Function({required bool sure}) onLeftBehind,
}) async {
  Map<String, dynamic> answer(Object? r) =>
      r is Map ? Map<String, dynamic>.from(r) : <String, dynamic>{};
  if ((clientId ?? '').isNotEmpty || name.isEmpty || gstin.isEmpty) {
    return answer(await convert(clientId));
  }

  final key = '$saleId|$name|$gstin';
  var mine = _kept[key];
  if (mine != null) mine.tries++; // a read of the last try is not told any more
  if (mine != null && mine.added) {
    final row = await look(mine.id).timeout(_lookFor, onTimeout: () => ClientRow.unknown);
    if (row == ClientRow.listed) mine.sure = true;
    if (row == ClientRow.deleted) mine = null;
  }
  final now = mine ?? _Kept(makeId());
  _kept[key] = now;
  final thisTry = now.tries;

  Future<Object?> ask() async {
    try {
      return await convert(now.id);
    } catch (e) {
      if (!_customerNotThere(e)) rethrow;
    }
    now.added = true;
    try {
      await add(now.id);
      now.sure = true;
    } catch (e) {
      debugPrint('[convert] client auto-create failed (non-fatal): $e');
      // Already there: an earlier try added them and its answer was lost.
      now.sure = e is PostgrestException && e.code == '23505';
      if (!now.sure && classifyFailure(e) != FailureKind.transport) now.added = false;
    }
    if (now.added) {
      try {
        return await convert(now.id);
      } catch (e) {
        if (!_customerNotThere(e)) rethrow;
        now.added = false;
      }
    }
    // Could not be added: the invoice is made without a customer, as before.
    return convert(null);
  }

  try {
    final data = answer(await ask());
    _kept.remove(key);
    return data;
  } catch (e) {
    if (now.added && classifyFailure(e) == FailureKind.refused) {
      if (now.sure) {
        onLeftBehind(sure: true);
      } else {
        unawaited(look(now.id).then((row) {
          if (!identical(_kept[key], now) || now.tries != thisTry) return;
          if (row == ClientRow.listed) onLeftBehind(sure: true);
          if (row == ClientRow.unknown) onLeftBehind(sure: false);
        }));
      }
    }
    rethrow;
  }
}
