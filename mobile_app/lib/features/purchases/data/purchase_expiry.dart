/// The expiry date of a purchase line, on the one batch the purchase makes.
///
/// process_purchase creates the line's product_batches row itself, with an id
/// only the server knows. The phone used to add a second, dated batch for the
/// same goods, so the shop's batches held twice what was bought. Now the date
/// is written on the purchase's own batch, found by purchase_id (as the web
/// does), and the phone never inserts a batch.
///
/// Offline. The date travels through the ordinary outbox as an 'upsert' of
/// product_batches, queued right after its process_purchase. The outbox sends
/// jobs in the order they were made, so the batch exists when the date gets
/// there. [PurchaseExpiryTransport] turns that job into the update; it also
/// catches a job an older version queued with a whole second batch in it.
/// Writing the same date twice changes nothing, so any resend is safe.
///
/// App killed half way. The date is noted in [PendingExpiries] before
/// process_purchase is sent and crossed out once it is saved or queued. What
/// is still there when the shop opens next is finished by [recoverExpiries].
library;

import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException, SupabaseClient;

const _table = 'product_batches';

/// Writes [expiryDate] on the batch of [purchaseId]; how many rows it reached.
typedef StampExpiry = Future<int> Function(
    {required String purchaseId, required String tenantId, required String? expiryDate});

StampExpiry supabaseStampExpiry(SupabaseClient Function() client) =>
    ({required purchaseId, required tenantId, required expiryDate}) async {
      final rows = await client()
          .from(_table)
          .update({'expiry_date': expiryDate})
          .eq('purchase_id', purchaseId)
          .eq('tenant_id', tenantId)
          .select('id')
          // As the outbox's own calls: then it is kept and sent later.
          .timeout(const Duration(seconds: 6));
      return (rows as List).length;
    };

/// The purchase is not on the server, so there is no batch to date. A refusal,
/// not a success: the outbox keeps the job for the owner, and its Retry works
/// once the purchase itself has gone through.
class NoBatchForExpiry extends PostgrestException {
  NoBatchForExpiry(String purchaseId)
      : super(
            message: 'The expiry date is not saved: purchase $purchaseId is not on the server yet',
            code: 'ZERO_ROWS');
}

/// Everything goes to [inner] as it is, except a product_batches row that
/// belongs to a purchase: that one becomes a date on the existing batch.
class PurchaseExpiryTransport implements SyncTransport {
  PurchaseExpiryTransport(this.inner, this.stamp);

  final SyncTransport inner;
  final StampExpiry stamp;

  @override
  Future<void> upsert(String table, Map<String, dynamic> row) async {
    final purchaseId = row['purchase_id'] as String?;
    if (table != _table || purchaseId == null) return inner.upsert(table, row);
    final n = await stamp(
        purchaseId: purchaseId,
        tenantId: row['tenant_id'] as String,
        expiryDate: row['expiry_date'] as String?);
    if (n == 0) throw NoBatchForExpiry(purchaseId);
  }

  @override
  Future<bool> isOnline() => inner.isOnline();
  @override
  Stream<bool> get onlineChanges => inner.onlineChanges;
  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) => inner.rpc(name, params);
  @override
  Future<void> update(String table, String id, Map<String, dynamic> fields) =>
      inner.update(table, id, fields);
  @override
  Future<void> softDelete(String table, String id) => inner.softDelete(table, id);
  @override
  Future<String?> rowTenant(String table, String id) => inner.rowTenant(table, id);
}

/// Dates noted before their purchase was sent, by purchase id.
class PendingExpiries {
  static const _key = 'purchase_expiry_pending_v1';

  // One change at a time, so two lines cannot overwrite each other's note.
  static Future<void> _last = Future.value();

  static Map<String, Map<String, dynamic>> _read(SharedPreferences p) {
    final raw = p.getString(_key);
    if (raw == null) return {};
    return (jsonDecode(raw) as Map).map(
        (k, v) => MapEntry(k as String, Map<String, dynamic>.from(v as Map)));
  }

  static Future<void> _change(void Function(Map<String, Map<String, dynamic>>) edit) {
    return _last = _last.then((_) async {
      try {
        final p = await SharedPreferences.getInstance();
        final all = _read(p);
        edit(all);
        await p.setString(_key, jsonEncode(all));
      } catch (e) {
        // The purchase itself must not stop for this note.
        debugPrint('[purchaseExpiry] note not kept: $e');
      }
    });
  }

  static Future<void> note(Map<String, dynamic> row) =>
      _change((all) => all[row['purchase_id'] as String] = row);
  static Future<void> settle(String purchaseId) => _change((all) => all.remove(purchaseId));

  static Future<List<Map<String, dynamic>>> of(String tenantId) async {
    await _last;
    try {
      final all = _read(await SharedPreferences.getInstance());
      return [for (final r in all.values) if (r['tenant_id'] == tenantId) r];
    } catch (e) {
      debugPrint('[purchaseExpiry] notes unreadable: $e');
      return const [];
    }
  }
}

/// One line of a purchase: the purchase, then its date.
///
/// [setExpiry] false leaves the batch's date alone; true with a null
/// [expiryDate] takes off a date an earlier Save of this line put there.
/// Throws what process_purchase throws. [expiryError] is set when the purchase
/// is saved but the server refused the date: say so.
Future<({bool queued, Object? expiryError})> sendPurchaseLine(
  SyncService svc,
  Map<String, dynamic> params, {
  required bool setExpiry,
  String? expiryDate,
}) async {
  if (!setExpiry) {
    return (queued: await svc.rpcOnlineOrQueue('process_purchase', params), expiryError: null);
  }
  final row = <String, dynamic>{
    'purchase_id': params['p_id'],
    'tenant_id': params['p_tenant_id'],
    'expiry_date': expiryDate,
  };
  final id = row['purchase_id'] as String;
  await PendingExpiries.note(row);
  // If this throws the note stays: a gateway error may have saved the purchase.
  final queued = await svc.rpcOnlineOrQueue('process_purchase', params);
  Object? refused;
  try {
    await _sendDate(svc, row);
  } catch (e) {
    debugPrint('[purchaseExpiry] date refused for $id: $e');
    refused = e;
  }
  await PendingExpiries.settle(id);
  return (queued: queued, expiryError: refused);
}

/// Finishes the dates an earlier run of the app left half way. Call once the
/// shop [tenantId] is signed in: signed out, every row would look missing.
Future<void> recoverExpiries(SyncService svc, String tenantId) async {
  for (final row in await PendingExpiries.of(tenantId)) {
    final id = row['purchase_id'] as String;
    try {
      await _sendDate(svc, row);
    } on NoBatchForExpiry {
      // The purchase never reached the server and the outbox does not hold it:
      // there are no goods to date.
      debugPrint('[purchaseExpiry] $id was never saved, its date is dropped');
    } catch (e) {
      debugPrint('[purchaseExpiry] date for $id kept for the next start: $e');
      continue;
    }
    await PendingExpiries.settle(id);
  }
}

/// Sends the date. The outbox itself queues it behind anything still owed; a
/// purchase the server REFUSED is not owed, it waits for the owner, so its
/// date is put behind it here and goes with the same Retry.
Future<void> _sendDate(SyncService svc, Map<String, dynamic> row) async {
  if (await _purchaseRefused(svc, row['purchase_id'] as String)) {
    await svc.queueMutation(targetTable: _table, action: 'upsert', payload: row);
  } else {
    await svc.upsertOnlineOrQueue(_table, row);
  }
}

Future<bool> _purchaseRefused(SyncService svc, String purchaseId) async {
  final db = svc.db;
  final jobs = await (db.select(db.syncMutations)
        ..where((t) =>
            t.targetTable.equals('rpc:process_purchase') & t.status.equals(JobStatus.failed)))
      .get();
  return jobs.any((j) => j.payload.contains('"$purchaseId"'));
}
