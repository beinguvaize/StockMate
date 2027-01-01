// Discarding a bill, a payment, a purchase, an expense or a new product the
// server refused.
//
// Never one that is saved, or may still be on its way. The answer to an
// earlier try can have been lost, and the refusal can be of a later one. So
// the server is asked first whether it has the entry:
//
//   it has it      nothing is discarded; the job is done, and what follows it
//                  is sent
//   it does not    the job goes, with its own payments and changes
//   (a cancelled bill or a removed payment: whether that is done already)
//   any doubt      nothing is discarded, and the phone says why: no internet,
//                  no answer, a lost sign-in, a read the rights cut short
//
// "No rows" is also the server's answer to nobody, and to another shop's
// sign-in. It counts only when the server takes this sign-in for this shop
// before and after the read, and then shows another row of the same list.
//
// The server's SELECT rule on these lists is `tenant_id = current_tenant_id()`.

import 'dart:async';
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

  /// What [askedIn] calls it, or 'change' for one the server is not asked about.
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
/// [id]: the key of the row's id in the job. [done]: for a job that changes a
/// row, the field that says it is done; null when the row itself says it.
///
/// Not among them: a stock change (the server lets no one read the ids it has
/// taken) and a change of a client, a supplier or the like, which leaves no
/// mark of its own.
({String what, String table, String id, String? done})? askedIn(SyncMutation j) =>
    switch ((j.action, j.rpcName ?? j.targetTable)) {
      ('rpc', 'process_sale') => (what: 'bill', table: 'sales', id: 'p_id', done: null),
      ('rpc', 'settle_client_payment') => (what: 'payment', table: 'client_payments', id: 'p_id', done: null),
      ('rpc', 'process_purchase') => (what: 'purchase', table: 'purchases', id: 'p_id', done: null),
      // The phone queues an expense only when it is new; a change goes at once.
      ('upsert', 'expenses') => (what: 'expense', table: 'expenses', id: 'id', done: null),
      ('upsert', 'products') => (what: 'product', table: 'products', id: 'id', done: null),
      ('rpc', 'void_sale') => (what: 'void', table: 'sales', id: 'p_id', done: 'voided_at'),
      ('rpc', 'delete_client_payment') =>
        (what: 'removal', table: 'client_payments', id: 'p_payment_id', done: 'deleted_at'),
      _ => null,
    };

const _rows = {'sales': 'bill', 'client_payments': 'payment', 'purchases': 'purchase', 'expenses': 'expense', 'products': 'product'};

Map<String, dynamic> jobPayload(SyncMutation j) {
  try {
    return Map<String, dynamic>.from(jsonDecode(j.payload) as Map);
  } catch (_) {
    return const {};
  }
}

/// The row a job makes or changes: its table and id.
(String, String)? _rowOf(SyncMutation j) {
  final p = jobPayload(j);
  final (table, id) = switch (j.rpcName) {
    _ when j.action != 'rpc' => (j.targetTable, p['id']),
    'process_sale' || 'void_sale' => ('sales', p['p_id']),
    'settle_client_payment' => ('client_payments', p['p_id']),
    'delete_client_payment' => ('client_payments', p['p_payment_id']),
    'adjust_inventory_atomic' => ('products', p['p_product_id']),
    _ => ('', null),
  };
  return id == null || table.isEmpty ? null : (table, '$id');
}

/// It names no shop, and neither this phone nor the server knows whose it is.
String _whose(SyncMutation j) =>
    'the server does not have this ${_rows[_rowOf(j)?.$1] ?? 'record'}. If you have another shop, sign in there. '
    'If not, share the export with support';

class _Kept implements Exception {
  const _Kept(this.why);
  final String why;
}

/// The phone's queue, whose Discard asks the server first, wherever it is
/// pressed (Sync Diagnostics, Sales on this phone). Everything else is
/// [SyncService] as it is.
class AskingSyncService extends SyncService {
  AskingSyncService(super.db, {required this.look, this.onAsking, this.onOutcome, super.transport, super.autoStart});

  final ServerLook look;

  /// Told when a Discard starts, with its end, to show that the server is being asked.
  final void Function(Future<void> end)? onAsking;

  /// Told what came of each Discard, to say it on the screen.
  final void Function(DiscardOutcome)? onOutcome;

  @override
  Future<void> discardJob(int jobId) => _running[jobId] ??= _askAndTell(jobId);

  /// A second press on the same job joins the first.
  final _running = <int, Future<void>>{};

  Future<void> _askAndTell(int jobId) async {
    final asking = _discard(jobId);
    onAsking?.call(asking);
    final outcome = await asking;
    _running.remove(jobId);
    onOutcome?.call(outcome);
  }

  Future<SyncMutation?> _job(int id) =>
      (db.select(db.syncMutations)..where((t) => t.id.equals(id))).getSingleOrNull();

  Future<DiscardOutcome> _discard(int jobId) async {
    var what = 'change';
    String? id;
    try {
      final job = await _job(jobId);
      final asked = job == null ? null : askedIn(job);
      final payload = job == null ? const <String, dynamic>{} : jobPayload(job);
      what = asked?.what ?? what;
      id = payload[asked?.id ?? 'p_id']?.toString();
      if (job?.status == JobStatus.discarded) return DiscardOutcome(DiscardKind.discarded, what: what, id: id);
      if (job?.status == JobStatus.success) return DiscardOutcome(DiscardKind.saved, what: what, id: id);
      if (job == null || job.status != JobStatus.failed) {
        throw const _Kept('it is not refused any more, so it may still be sent');
      }
      if (!await transport.isOnline()) throw const _Kept('there is no internet');
      final of = _shopIn(job) ?? await _shopOfMaker(job);
      final shop = await _signedIn(of);
      final own = job.rpcName == 'process_sale' && id != null ? await _ownPayments(id) : const <SyncMutation>[];
      final changes = asked?.what == 'product' ? await _changesOf(job) : const <SyncMutation>[];

      if (asked != null) {
        if (id == null || id.isEmpty) throw const _Kept('it has no id to ask the server about');
        final row = await look.row(asked.table, shop, id);
        if (row == null && of == null) throw _Kept(_whose(job));
        if (row != null && (asked.done == null || row[asked.done] != null)) return await _saved(job, asked.what, id, row);
        for (final p in own) {
          if (await look.row('client_payments', shop, jobPayload(p)['p_id'].toString()) != null) {
            throw const _Kept('the server has its payment already, but not the bill. Share the export with support');
          }
        }
        await _signedIn(shop);
        for (final table in [if (row == null) asked.table, if (own.isNotEmpty) 'client_payments']) {
          if (await look.row(table, shop) == null) {
            final one = _rows[table];
            throw _Kept('the server shows no ${one}s of this shop at all to this sign-in, so it cannot be sure. '
                'Is this the first $one of the shop? Save another $one, then discard this one. '
                'Or correct the reason and press Retry');
          }
        }
      } else if (of == null) {
        final row = job.action == 'rpc' ? null : await look.row(job.targetTable, shop, '${payload['id']}');
        if (row == null) throw _Kept(_whose(job));
      }

      await db.transaction(() async {
        // Tried again meanwhile: what the server said is about an older try.
        final now = await _job(jobId);
        if (now?.status == JobStatus.discarded) return;
        if (now?.status != JobStatus.failed || now?.attempts != job.attempts || now?.lastAttemptAt != job.lastAttemptAt) {
          throw const _Kept('it was tried again meanwhile. Look at it again');
        }
        await super.discardJob(jobId);
        for (final p in [...own, ...changes]) {
          await (db.update(db.syncMutations)
                ..where((t) => t.id.equals(p.id) & t.status.isIn(const [JobStatus.pending, JobStatus.failed])))
              .write(SyncMutationsCompanion(
            status: const Value(JobStatus.discarded),
            lastError: Value('Its ${asked?.what == 'product' ? 'product' : 'sale'} was discarded (discarded by owner)'),
          ));
        }
        // It is nowhere but on this phone: a bill with it would be refused too.
        if (asked?.what == 'product') await (db.delete(db.products)..where((t) => t.id.equals(id!))).go();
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

  String? _shopIn(SyncMutation j) => (jobPayload(j)['p_tenant_id'] ?? jobPayload(j)['tenant_id'])?.toString();

  /// The shop of the job, sent or discarded ones included, that made the row [job] changes.
  Future<String?> _shopOfMaker(SyncMutation job) async {
    final row = _rowOf(job);
    if (row == null) return null;
    final makers = await (db.select(db.syncMutations)
          ..where((t) =>
              (t.rpcName.isIn(const ['process_sale', 'settle_client_payment']) | t.action.equals('upsert')) &
              t.payload.contains(row.$2)))
        .get();
    return makers.where((m) => m.id != job.id && _rowOf(m) == row).map(_shopIn).nonNulls.firstOrNull;
  }

  /// Changes of the new product [job] makes that are still here.
  Future<List<SyncMutation>> _changesOf(SyncMutation job) async {
    final rows = await (db.select(db.syncMutations)
          ..where((t) => t.status.isIn([...JobStatus.owed, JobStatus.failed])))
        .get();
    return [for (final r in rows) if (r.id != job.id && _rowOf(r) == _rowOf(job)) r];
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

  Future<void> _again(SyncMutation r) => (db.update(db.syncMutations)..where((t) => t.id.equals(r.id))).write(
      SyncMutationsCompanion(
          status: const Value(JobStatus.pending), attempts: const Value(0), nextAttemptAt: Value(DateTime.now())));

  /// The server has it: the job is done, as if its answer had come.
  Future<DiscardOutcome> _saved(SyncMutation job, String what, String id, Map<String, dynamic> row) async {
    await (db.update(db.syncMutations)..where((t) => t.id.equals(job.id) & t.status.equals(JobStatus.failed))).write(
        const SyncMutationsCompanion(
            status: Value(JobStatus.success), isSynced: Value(true), lastError: Value(null)));
    // A change or a payment that was refused because the bill or the product "was not there" goes again.
    if (what == 'product') {
      for (final r in await _changesOf(job)) {
        // One whose outcome is not known is never sent again by itself.
        if (r.status != JobStatus.failed || (r.lastError ?? '').startsWith(SyncService.kUnconfirmed)) continue;
        await _again(r);
      }
    }
    if (what == 'bill') {
      final failed = await (db.select(db.syncMutations)..where((t) => t.status.equals(JobStatus.failed))).get();
      final own = {for (final p in await _ownPayments(id)) p.id};
      for (final r in failed) {
        final change = (r.action == 'update' && r.targetTable == 'sales' && jobPayload(r)['id'] == id) ||
            (r.rpcName == 'void_sale' && jobPayload(r)['p_id'] == id);
        if (!change && !own.contains(r.id)) continue;
        await _again(r);
      }
    }
    // Not waited for: what it has to send can take minutes, and the answer is known.
    unawaited(sync(force: true).catchError((Object e) {
      debugPrint('[discard] what waits behind job=${job.id} was not sent; the next sync tries again: $e');
    }));
    final done = askedIn(job)?.done != null;
    final amount = row['totalAmount'] ?? row['total_amount'] ?? row['amount'];
    return DiscardOutcome(DiscardKind.saved,
        what: what,
        id: id,
        amount: amount is num ? amount.toDouble() : null,
        gone: done ? null : row['deleted_at'] != null ? 'deleted' : row['voided_at'] != null ? 'cancelled' : null);
  }
}
