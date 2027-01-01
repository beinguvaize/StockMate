// Discarding a bill, a payment or a purchase the server refused.
//
// Never one that is saved, or may still be on its way. The answer to an
// earlier try can have been lost, and the refusal can be of a later one. So
// the server is asked first whether it has the entry:
//
//   it has it      nothing is discarded; the job is done, and what follows it
//                  is sent
//   it does not    the job goes, with its own payments and changes
//   any doubt      nothing is discarded, and the phone says why: no internet,
//                  no answer, a lost sign-in, a read the rights cut short
//
// "No rows" is also the server's answer to nobody, and to another shop's
// sign-in. It counts only when the server takes this sign-in for this shop
// before and after the read, and then shows another row of the same list.
//
// The server's SELECT rule on these lists is `tenant_id = current_tenant_id()`.

import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/supabase/client.dart';

/// What is asked of the server. Tests hand in a fake.
abstract class ServerLook {
  /// The shop the server takes this sign-in for; null: signed out.
  Future<String?> shop();

  /// The row [id] of [table] in [shop], or with no [id] any one row of it.
  Future<Map<String, dynamic>?> row(String table, String shop, [String? id]);
}

class SupabaseServerLook implements ServerLook {
  static const _wait = Duration(seconds: 10);

  @override
  Future<String?> shop() async =>
      (await supabase.rpc('current_tenant_id').timeout(_wait))?.toString();

  @override
  Future<Map<String, dynamic>?> row(String table, String shop, [String? id]) async {
    var q = supabase.from(table).select().eq('tenant_id', shop);
    if (id != null) q = q.eq('id', id);
    final rows = await q.limit(1).timeout(_wait);
    return rows.isEmpty ? null : rows.first;
  }
}

enum DiscardKind { discarded, saved, kept }

class DiscardOutcome {
  const DiscardOutcome(this.kind, {this.what = 'change', this.id, this.why, this.amount, this.gone});
  final DiscardKind kind;

  /// bill, payment, purchase or change.
  final String what;
  final String? id;

  /// Why nothing was discarded.
  final String? why;

  /// What the server has it for.
  final double? amount;

  /// 'deleted' or 'cancelled' on the server since.
  final String? gone;
}

/// Where the server keeps what a job makes, for the jobs it can be asked about.
({String what, String table, String many})? askedIn(SyncMutation j) => j.action != 'rpc'
    ? null
    : switch (j.rpcName) {
        'process_sale' => (what: 'bill', table: 'sales', many: 'bills'),
        'settle_client_payment' => (what: 'payment', table: 'client_payments', many: 'payments'),
        'process_purchase' => (what: 'purchase', table: 'purchases', many: 'purchases'),
        _ => null,
      };

Map<String, dynamic> jobPayload(SyncMutation j) {
  try {
    return Map<String, dynamic>.from(jsonDecode(j.payload) as Map);
  } catch (_) {
    return const {};
  }
}

class _Kept implements Exception {
  const _Kept(this.why);
  final String why;
}

/// The phone's queue, whose Discard asks the server first, wherever it is
/// pressed (Sync Diagnostics, Sales on this phone). Everything else is
/// [SyncService] as it is.
class AskingSyncService extends SyncService {
  AskingSyncService(super.db, {required this.look, this.onOutcome, super.transport, super.autoStart});

  final ServerLook look;

  /// Told what came of each Discard, to say it on the screen.
  final void Function(DiscardOutcome)? onOutcome;

  @override
  Future<void> discardJob(int jobId) async {
    final outcome = await _discard(jobId);
    onOutcome?.call(outcome);
  }

  Future<SyncMutation?> _job(int id) =>
      (db.select(db.syncMutations)..where((t) => t.id.equals(id))).getSingleOrNull();

  Future<DiscardOutcome> _discard(int jobId) async {
    var what = 'change';
    String? id;
    try {
      final job = await _job(jobId);
      if (job == null || job.status != JobStatus.failed) {
        throw const _Kept('it is not refused any more, so it may still be sent');
      }
      final asked = askedIn(job);
      final payload = jobPayload(job);
      what = asked?.what ?? what;
      id = payload['p_id']?.toString();
      if (!await transport.isOnline()) throw const _Kept('there is no internet');
      final shop = await _signedIn(payload['p_tenant_id'] ?? payload['tenant_id']);
      final own = job.rpcName == 'process_sale' && id != null ? await _ownPayments(id) : const <SyncMutation>[];

      if (asked != null) {
        if (id == null || id.isEmpty) throw const _Kept('it has no id to ask the server about');
        final row = await look.row(asked.table, shop, id);
        if (row != null) return await _saved(job, asked.what, id, row);
        for (final p in own) {
          if (await look.row('client_payments', shop, jobPayload(p)['p_id'].toString()) != null) {
            throw const _Kept('the server has its payment already, but not the bill. Share the export with support');
          }
        }
        await _signedIn(shop);
        for (final (table, many) in [(asked.table, asked.many), if (own.isNotEmpty) ('client_payments', 'payments')]) {
          if (await look.row(table, shop) == null) {
            throw _Kept('the server shows no $many of this shop at all to this sign-in, so it cannot be sure');
          }
        }
      }

      await db.transaction(() async {
        // Tried again meanwhile: what the server said is about an older try.
        final now = await _job(jobId);
        if (now?.status != JobStatus.failed || now?.attempts != job.attempts || now?.lastAttemptAt != job.lastAttemptAt) {
          throw const _Kept('it was tried again meanwhile. Look at it again');
        }
        await super.discardJob(jobId);
        for (final p in own) {
          await (db.update(db.syncMutations)
                ..where((t) => t.id.equals(p.id) & t.status.isIn(const [JobStatus.pending, JobStatus.failed])))
              .write(const SyncMutationsCompanion(
            status: Value(JobStatus.discarded),
            lastError: Value('Its sale was discarded (discarded by owner)'),
          ));
        }
      });
      return DiscardOutcome(DiscardKind.discarded, what: what, id: id);
    } on _Kept catch (k) {
      return DiscardOutcome(DiscardKind.kept, what: what, id: id, why: k.why);
    } catch (e) {
      debugPrint('[discard] job=$jobId: the server could not be asked: $e');
      final why = switch (classifyFailure(e)) {
        FailureKind.transport => 'the server did not answer',
        FailureKind.auth => 'the sign-in has run out. Sign in again',
        FailureKind.refused => 'the server could not be asked. ($e)',
      };
      return DiscardOutcome(DiscardKind.kept, what: what, id: id, why: why);
    }
  }

  /// The shop of this sign-in; the job's own, when it names one.
  Future<String> _signedIn(Object? of) async {
    final shop = await look.shop();
    if (shop == null || shop.isEmpty) throw const _Kept('the server does not know this sign-in. Sign in again');
    if (of != null && of.toString() != shop) throw const _Kept('it belongs to another shop than the one signed in');
    return shop;
  }

  /// Payments still here that are for bill [saleId] and no other.
  Future<List<SyncMutation>> _ownPayments(String saleId) async {
    final rows = await (db.select(db.syncMutations)
          ..where((t) =>
              t.rpcName.equals('settle_client_payment') & t.status.isIn([...JobStatus.owed, JobStatus.failed])))
        .get();
    final names = {saleId, 'SALE:$saleId', 'INV-$saleId'};
    return [
      for (final r in rows)
        if (jobPayload(r)['p_bills'] case final List b when b.isNotEmpty && b.every(names.contains)) r
    ];
  }

  /// The server has it: the job is done, as if its answer had come.
  Future<DiscardOutcome> _saved(SyncMutation job, String what, String id, Map<String, dynamic> row) async {
    await (db.update(db.syncMutations)..where((t) => t.id.equals(job.id) & t.status.equals(JobStatus.failed))).write(
        const SyncMutationsCompanion(
            status: Value(JobStatus.success), isSynced: Value(true), lastError: Value(null)));
    // A change or a payment that was refused because the bill "was not there" goes again.
    if (what == 'bill') {
      final failed = await (db.select(db.syncMutations)..where((t) => t.status.equals(JobStatus.failed))).get();
      final own = {for (final p in await _ownPayments(id)) p.id};
      for (final r in failed) {
        final change = (r.action == 'update' && r.targetTable == 'sales' && jobPayload(r)['id'] == id) ||
            (r.rpcName == 'void_sale' && jobPayload(r)['p_id'] == id);
        if (!change && !own.contains(r.id)) continue;
        await (db.update(db.syncMutations)..where((t) => t.id.equals(r.id))).write(SyncMutationsCompanion(
            status: const Value(JobStatus.pending), attempts: const Value(0), nextAttemptAt: Value(DateTime.now())));
      }
    }
    await sync(force: true);
    final amount = row['totalAmount'] ?? row['total_amount'] ?? row['amount'];
    return DiscardOutcome(DiscardKind.saved,
        what: what,
        id: id,
        amount: amount is num ? amount.toDouble() : null,
        gone: row['deleted_at'] != null ? 'deleted' : row['voided_at'] != null ? 'cancelled' : null);
  }
}
