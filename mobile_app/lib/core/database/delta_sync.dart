// Delta sync: the phone fetches only the rows that changed.
//
// WHEN a round runs is not decided here: the shop's sync_mode and the pacer
// (sync_modes.dart, backstop_pacer.dart, realtime_sync.dart) decide that, as
// in 1.7.42. This file decides WHAT a round fetches:
//
//  1. One cheap call, phone_sync_probe, asks per table "how many rows have
//     updated_at after my watermark, and what is the newest updated_at?", and
//     for the hard-deletable tables which ids were deleted since. It also
//     returns the server clock and the shop's last restore.
//  2. Only a table whose answer differs from what the phone holds is fetched,
//     and only its rows with updated_at > watermark, soft-deleted ones
//     included so deletions arrive.
//  3. The rows are merged into sync_rows (and the offline cache table for a
//     mirrored one) by the row's server updated_at: an older copy never
//     replaces a newer one, and a row the phone changed locally a moment ago
//     is kept until the server has a newer one.
//
// Watermarks are the SERVER clock (probe "now" minus [DeltaSync.overlap]),
// never the phone's, so a phone with a wrong clock syncs correctly. The
// overlap re-reads a short window so a transaction that started before the
// watermark but committed after it is still picked up; the merge is
// idempotent, so reading a row twice changes nothing. A round that fails
// leaves the watermark of every table it had not finished where it was.
//
// A full reload happens only when the phone's copy cannot be trusted: the
// first round for a shop (sign-in, shop switch, this update), a changed
// column list, a restore of the shop, deletions eating into a capped list,
// held rows that do not add up to what was recorded, an offline cache table
// missing rows, and once a day as a safety net (off-peak, jittered).

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show PostgrestException;

import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/mirror_tables.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/main.dart' show databaseProvider;

/// Requests and rows the phone's list sync has made. A debug counter: tests
/// read it, and `[sync-meter]` lines in the log show it on a device.
class SyncMeter {
  static int requests = 0;
  static int rows = 0;
  static void reset() {
    requests = 0;
    rows = 0;
  }

  static void count(int rowCount) {
    requests++;
    rows += rowCount;
  }
}

/// Where a mirrored table's rows live locally (mirror_tables.dart).
class MirrorOps {
  const MirrorOps(this.table, this.build, {this.localKey = 'id'});
  final TableInfo Function(AppDatabase db) table;
  final Insertable Function(Map<String, dynamic> row) build;

  /// The local primary key column: 'id', or 'tenant_id' for the one-row
  /// business profile.
  final String localKey;

  Future<void> upsert(AppDatabase db, Map<String, dynamic> row) =>
      db.into(table(db)).insert(build(row), mode: InsertMode.insertOrReplace);

  Future<void> remove(AppDatabase db, String id, String tenant) async {
    final t = table(db);
    await db.customStatement(
        'DELETE FROM ${t.actualTableName} WHERE $localKey = ?',
        [localKey == 'tenant_id' ? tenant : id]);
    db.notifyUpdates({TableUpdate.onTable(t, kind: UpdateKind.delete)});
  }

  /// Rows this shop has in the local table.
  Future<int> count(AppDatabase db, String tenant) async {
    final t = table(db);
    final r = await db.customSelect(
        'SELECT count(*) AS n FROM ${t.actualTableName} WHERE tenant_id = ?',
        variables: [Variable.withString(tenant)]).getSingle();
    return r.read<int>('n');
  }
}

/// One synced table: what to select, how the screen orders it, how many it
/// shows, and where the rows go.
class DeltaSpec {
  const DeltaSpec(this.table, this.cols,
      {String? key,
      this.sortCol,
      this.limit,
      this.mirror,
      this.hardDelete = false,
      this.liveGt,
      String? from})
      : _key = key,
        from = from ?? table;

  /// The server table: what the probe is asked about.
  final String table;

  /// Where the rows are read: the table, or a view with fewer columns of it.
  final String from;
  final String? _key;

  /// The name its watermark and rows are kept under. One server table can be
  /// synced twice under two keys: a screen's list and the offline cache.
  String get key => _key ?? table;

  /// null: rows are kept as JSON in sync_rows for a screen's list. Otherwise
  /// they are written into this Drift table.
  final MirrorOps? mirror;

  /// The table has no soft delete, so deletions come as tombstones.
  final bool hardDelete;

  /// A row is held only while this column is above this value
  /// (product_batches: lots with stock left).
  final (String, num)? liveGt;

  bool isLive(Map<String, dynamic> row) {
    if (row['deleted_at'] != null) return false;
    final g = liveGt;
    if (g == null) return true;
    final v = row[g.$1];
    return (v is num ? v : num.tryParse('$v') ?? 0) > g.$2;
  }

  /// A capped screen list must not come up short after deletions.
  bool get refills => mirror == null && limit != null;

  /// What to select. The screens' lists take `*`, exactly what their old
  /// full fetch selected, so a row reads the same either way; the offline
  /// cache takes what the old pull selected plus updated_at / deleted_at.
  final String cols;

  /// The list's newest-first key; null = no server-side cap (clients and
  /// products are held whole).
  final String? sortCol;

  /// The screen shows this many, newest first (the old `.limit()`).
  final int? limit;

  /// recentSalesProvider: `order by created_at desc limit 500`.
  static const sales = DeltaSpec('sales', '*', sortCol: 'created_at', limit: 500);

  /// clientsProvider: every live client (the screen sorts by name).
  static const clients = DeltaSpec('clients', '*');

  /// productsProvider: every live product, into the local products table.
  static const products = DeltaSpec('products', '*', mirror: productsMirror);

  /// expensesProvider: `order by created_at desc limit 100`.
  static const expenses = DeltaSpec('expenses', '*', sortCol: 'created_at', limit: 100);

  /// The screens' lists.
  static const lists = [sales, clients, products, expenses];

  /// Every key: the lists plus the 18-table offline cache (products is both).
  static final List<DeltaSpec> all = [
    ...lists,
    ...mirrorSpecs.where((m) => !lists.any((l) => l.key == m.key)),
  ];

  static DeltaSpec? byKey(String k) {
    for (final s in all) {
      if (s.key == k) return s;
    }
    return null;
  }
}

/// The dashboard reads these directly; the probe reports (newest updated_at,
/// row count) for each so the phone refetches the figures only when they move.
const signalTables = ['purchases', 'day_book', 'employees', 'routes'];

/// The server has no phone_sync_probe (a server older than 20261201), or
/// refuses it. Callers fall back to the old full fetch.
class DeltaUnsupported implements Exception {
  const DeltaUnsupported(this.reason);
  final String reason;
  @override
  String toString() => 'DeltaUnsupported: $reason';
}

/// A request to the server failed (offline, timeout, server error). The
/// phone's copy is untouched and still trusted; the caller shows it.
class DeltaNetError implements Exception {
  const DeltaNetError(this.cause);
  final Object cause;
  @override
  String toString() => 'DeltaNetError: $cause';
}

abstract class DeltaRemote {
  Future<Map<String, dynamic>> probe(String tenantId, Map<String, dynamic> since);

  /// Rows with updated_at > [sinceIso], deleted included, ordered by
  /// (updated_at, id). [afterUpd]/[afterId]: continue after that row (keyset
  /// paging, so a row changing while the pages are read cannot shift the
  /// next page and be skipped).
  Future<List<Map<String, dynamic>>> changed(
      DeltaSpec spec, String tenantId, String sinceIso,
      {String? afterUpd, String? afterId, int limit = 1000});

  /// Live rows. Capped spec: newest [DeltaSpec.sortCol] first (id as the
  /// tie-break), [limit] rows. Otherwise by id, after [afterId].
  Future<List<Map<String, dynamic>>> full(DeltaSpec spec, String tenantId,
      {String? afterId, int limit = 1000});
}

class SupabaseDeltaRemote implements DeltaRemote {
  final Set<String> _starTables = {};

  String _cols(DeltaSpec s) => _starTables.contains(s.table) ? '*' : s.cols;

  bool _missingColumn(Object e) =>
      e is PostgrestException &&
      (e.code == '42703' || e.code == 'PGRST204' ||
          e.message.contains('does not exist'));

  Future<List<Map<String, dynamic>>> _withCols(DeltaSpec s,
      Future<dynamic> Function(String cols) run) async {
    dynamic res;
    try {
      res = await run(_cols(s));
    } catch (e) {
      if (_starTables.contains(s.table) || !_missingColumn(e)) rethrow;
      debugPrint('[delta] ${s.table}: column list refused, using *: $e');
      _starTables.add(s.table);
      res = await run('*');
    }
    final rows = (res as List).cast<Map<String, dynamic>>();
    SyncMeter.count(rows.length);
    return rows;
  }

  @override
  Future<Map<String, dynamic>> probe(
      String tenantId, Map<String, dynamic> since) async {
    try {
      final r = await supabase.rpc('phone_sync_probe',
          params: {'p_tenant_id': tenantId, 'p_since': since});
      SyncMeter.count(0);
      // The server answered, but not with a probe answer: use the old fetch
      // for this call rather than treating the phone as offline.
      if (r is! Map || r['now'] == null) {
        throw DeltaUnsupported('probe gave no answer: ${r.runtimeType}');
      }
      return Map<String, dynamic>.from(r);
    } on PostgrestException catch (e) {
      SyncMeter.count(0);
      if (e.code == 'PGRST202' || e.code == '42883') {
        throw const DeltaUnsupported('phone_sync_probe is not on this server');
      }
      if (e.code == '42501') throw DeltaUnsupported(e.message);
      rethrow;
    }
  }

  @override
  Future<List<Map<String, dynamic>>> changed(
          DeltaSpec spec, String tenantId, String sinceIso,
          {String? afterUpd, String? afterId, int limit = 1000}) =>
      _withCols(spec, (cols) {
        var q = supabase
            .from(spec.from)
            .select(cols)
            .eq('tenant_id', tenantId)
            .gt('updated_at', sinceIso);
        if (afterUpd != null && afterId != null) {
          q = q.or('updated_at.gt."$afterUpd",'
              'and(updated_at.eq."$afterUpd",id.gt."$afterId")');
        }
        return q
            .order('updated_at', ascending: true)
            .order('id', ascending: true)
            .limit(limit);
      });

  @override
  Future<List<Map<String, dynamic>>> full(DeltaSpec spec, String tenantId,
          {String? afterId, int limit = 1000}) =>
      _withCols(spec, (cols) {
        var q = supabase
            .from(spec.from)
            .select(cols)
            .eq('tenant_id', tenantId)
            .isFilter('deleted_at', null);
        if (spec.liveGt != null) q = q.gt(spec.liveGt!.$1, spec.liveGt!.$2);
        if (spec.limit != null && spec.sortCol != null) {
          return q
              .order(spec.sortCol!, ascending: false)
              .order('id', ascending: false)
              .limit(limit);
        }
        if (afterId != null) q = q.gt('id', afterId);
        return q.order('id', ascending: true).limit(limit);
      });
}

// ── time ────────────────────────────────────────────────────────────────────

/// Server timestamp → microseconds since epoch (UTC). Null when absent.
int? serverMicros(dynamic v) {
  if (v == null) return null;
  final d = DateTime.tryParse(v.toString());
  return d?.toUtc().microsecondsSinceEpoch;
}

String microsIso(int micros) =>
    DateTime.fromMicrosecondsSinceEpoch(micros, isUtc: true).toIso8601String();

// ── local store ─────────────────────────────────────────────────────────────

class DeltaMark {
  DeltaMark({this.since, this.lastFull, this.cols, this.boundary, this.complete0, this.meta});
  int? since;
  int? lastFull;
  String? cols;
  int? boundary;
  int? complete0;
  Map<String, dynamic>? meta;
}

/// sync_rows / sync_marks (see deltaSyncTablesSql in database.dart).
class DeltaStore {
  DeltaStore(this.db, {int Function()? nowMs})
      : _nowMs = nowMs ?? (() => DateTime.now().millisecondsSinceEpoch);
  final AppDatabase db;
  final int Function() _nowMs;

  /// How long a local write on a row outranks the server's copy of the same
  /// version. Long enough for the write to reach the server and come back;
  /// short enough that a write the server refused does not hide its row for
  /// good. The phone clock is used only for this flag, never a watermark.
  static const dirtyFor = Duration(minutes: 10);

  static const _probeKey = '_probe';
  static const _activeTenant = '*';
  static const _activeKey = '_active';

  Future<Map<String, DeltaMark>> marks(String tenant) async {
    final rows = await db.customSelect(
        'SELECT * FROM sync_marks WHERE tenant_id = ?',
        variables: [Variable.withString(tenant)]).get();
    return {
      for (final r in rows)
        r.read<String>('tbl'): DeltaMark(
          since: r.readNullable<int>('since'),
          lastFull: r.readNullable<int>('last_full'),
          cols: r.readNullable<String>('cols'),
          boundary: r.readNullable<int>('boundary'),
          complete0: r.readNullable<int>('complete0'),
          meta: r.readNullable<String>('meta') == null
              ? null
              : jsonDecode(r.read<String>('meta')) as Map<String, dynamic>,
        ),
    };
  }

  Future<void> putMark(String tenant, String tbl, DeltaMark m) =>
      db.customStatement(
          'INSERT OR REPLACE INTO sync_marks '
          '(tenant_id, tbl, since, last_full, cols, boundary, complete0, meta) '
          'VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [tenant, tbl, m.since, m.lastFull, m.cols, m.boundary, m.complete0,
            m.meta == null ? null : jsonEncode(m.meta)]);

  Future<void> putProbeMark(String tenant, Map<String, dynamic> meta) =>
      putMark(tenant, _probeKey, DeltaMark(meta: meta));

  /// Forget the watermarks so the next round reloads in full. The rows stay
  /// until the reload replaces them, but are no longer trusted (see
  /// [DeltaSync.heldOrNull]).
  Future<void> forgetTenant(String tenant, {bool keepProbe = false}) =>
      db.customStatement(
          keepProbe
              ? "DELETE FROM sync_marks WHERE tenant_id = ? AND tbl <> '$_probeKey'"
              : 'DELETE FROM sync_marks WHERE tenant_id = ?',
          [tenant]);

  Future<void> forgetAll() => db.customStatement('DELETE FROM sync_marks');

  Future<String?> activeTenant() async {
    final m = (await marks(_activeTenant))[_activeKey];
    return m?.meta?['tenant'] as String?;
  }

  Future<void> setActiveTenant(String tenant) => putMark(
      _activeTenant, _activeKey, DeltaMark(meta: {'tenant': tenant}));

  Future<int> liveCount(String tenant, String key) async {
    final r = await db.customSelect(
        'SELECT count(*) AS n FROM sync_rows WHERE tenant_id = ? AND tbl = ? AND live = 1',
        variables: [Variable.withString(tenant), Variable.withString(key)]).getSingle();
    return r.read<int>('n');
  }

  Future<int> liveAbove(String tenant, String key, int? boundary) async {
    final r = await db.customSelect(
        'SELECT count(*) AS n FROM sync_rows '
        'WHERE tenant_id = ? AND tbl = ? AND live = 1 AND sort > ?',
        variables: [
          Variable.withString(tenant),
          Variable.withString(key),
          Variable.withInt(boundary ?? _minSort),
        ]).getSingle();
    return r.read<int>('n');
  }

  static const _minSort = -(1 << 62);

  /// Where a row with no sort value goes: first, as Postgres puts NULLs first
  /// in `order by ... desc`, so the list matches the server's.
  static const maxSort = 1 << 62;

  static int sortOf(DeltaSpec spec, Map<String, dynamic> row) =>
      spec.sortCol == null ? 0 : (serverMicros(row[spec.sortCol]) ?? maxSort);

  /// Live rows newest first, capped at the spec's limit, only from the part of
  /// the list the phone is known to hold completely.
  Future<List<Map<String, dynamic>>> read(
      String tenant, DeltaSpec spec, DeltaMark? mark) async {
    final rows = await db.customSelect(
        'SELECT json FROM sync_rows '
        'WHERE tenant_id = ? AND tbl = ? AND live = 1 AND sort > ? '
        'ORDER BY sort DESC, id DESC${spec.limit != null ? ' LIMIT ${spec.limit}' : ''}',
        variables: [
          Variable.withString(tenant),
          Variable.withString(spec.key),
          Variable.withInt(mark?.boundary ?? _minSort),
        ]).get();
    return [
      for (final r in rows)
        if (r.readNullable<String>('json') != null)
          jsonDecode(r.read<String>('json')) as Map<String, dynamic>,
    ];
  }

  /// A local write is on top of this row: keep it until the server has a
  /// newer version than the one it was made on (or [dirtyFor] passes).
  Future<void> markDirty(String tenant, String key, String id) async {
    try {
      await db.customStatement(
          'UPDATE sync_rows SET dirty = ? WHERE tenant_id = ? AND tbl = ? AND id = ?',
          [_nowMs(), tenant, key, id]);
    } catch (e) {
      // A cache flag, not the user's data: the write itself already landed.
      debugPrint('[delta] markDirty $key/$id failed: $e');
    }
  }

  Dirt _dirt(int dirty) {
    if (dirty <= 0) return Dirt.clean;
    final age = _nowMs() - dirty;
    return age >= 0 && age < dirtyFor.inMilliseconds ? Dirt.active : Dirt.stale;
  }

  /// The smallest server updated_at a local write held back in the last
  /// [apply]: the round keeps its watermark below it, so that row is read
  /// again until the server's copy can be taken.
  int? lastHeldBack;

  /// Merge server rows. Returns how many changed what the phone holds.
  ///
  /// [snapshot]: these are ALL the live rows (a full reload), so rows held but
  /// absent are gone from the server -- dropped, unless a local write is on
  /// them. A capped offline cache (newest 500) keeps its older rows, as the
  /// old full pull did.
  Future<int> apply(String tenant, DeltaSpec spec, List<Map<String, dynamic>> rows,
      {bool snapshot = false}) async {
    var changed = 0;
    int? heldBack;
    final m = spec.mirror;
    await db.transaction(() async {
      final held = await _held(tenant, spec.key);
      final seen = <String>{};
      for (final row in rows) {
        final id = row['id']?.toString();
        if (id == null) continue;
        seen.add(id);
        final upd = serverMicros(row['updated_at']) ?? 0;
        final live = spec.isLive(row);
        final h = held[id];
        if (!shouldApply(heldUpd: h?.$1, dirt: h?.$2 ?? Dirt.clean, heldLive: h?.$3,
            incomingUpd: upd, incomingLive: live)) {
          if (h?.$2 == Dirt.active) {
            final hb = heldBack;
            heldBack = hb == null ? upd : min(hb, upd);
          } else if (snapshot && m != null && live) {
            // Same version, but a full reload also puts back an offline
            // cache row that went missing locally (why the reload ran).
            await m.upsert(db, row);
          }
          continue;
        }
        changed++;
        await db.customStatement(
            'INSERT OR REPLACE INTO sync_rows (tenant_id, tbl, id, upd, sort, live, dirty, json) '
            'VALUES (?, ?, ?, ?, ?, ?, 0, ?)',
            [tenant, spec.key, id, upd,
              sortOf(spec, row),
              live ? 1 : 0,
              m == null && live ? jsonEncode(row) : null]);
        if (m != null) {
          if (live) {
            await m.upsert(db, row);
          } else {
            await m.remove(db, id, tenant);
          }
        }
      }
      if (snapshot && !(m != null && spec.limit != null)) {
        for (final e in held.entries) {
          if (seen.contains(e.key) || e.value.$2 == Dirt.active) continue;
          if (e.value.$3) changed++;
          await _drop(tenant, spec, e.key);
        }
      }
    });
    lastHeldBack = heldBack;
    return changed;
  }

  /// Hard deletes, as [id, deleted_at] pairs from the probe. A row is dropped
  /// only if what the phone holds is older than the delete: one deleted and
  /// written again under the same id stays.
  Future<int> applyTombstones(String tenant, DeltaSpec spec, List<dynamic> pairs) async {
    if (pairs.isEmpty) return 0;
    var changed = 0;
    await db.transaction(() async {
      final held = await _held(tenant, spec.key);
      for (final p in pairs) {
        if (p is! List || p.isEmpty) continue;
        final id = p[0].toString();
        final at = p.length > 1 ? serverMicros(p[1]) : null;
        final h = held[id];
        if (h != null && at != null && h.$1 >= at) continue;
        // Not tracked yet but maybe in the offline cache: drop it there too.
        if (h == null || h.$3) changed++;
        await _drop(tenant, spec, id);
      }
    });
    return changed;
  }

  Future<Map<String, (int, Dirt, bool)>> _held(String tenant, String key) async => {
        for (final r in await db.customSelect(
            'SELECT id, upd, dirty, live FROM sync_rows WHERE tenant_id = ? AND tbl = ?',
            variables: [Variable.withString(tenant), Variable.withString(key)]).get())
          r.read<String>('id'):
              (r.read<int>('upd'), _dirt(r.read<int>('dirty')), r.read<int>('live') == 1),
      };

  Future<void> _drop(String tenant, DeltaSpec spec, String id) async {
    await db.customStatement(
        'DELETE FROM sync_rows WHERE tenant_id = ? AND tbl = ? AND id = ?',
        [tenant, spec.key, id]);
    await spec.mirror?.remove(db, id, tenant);
  }
}

/// A local write on a held row: none, recent (it outranks the server's copy
/// of the same version), or old enough that the server's copy wins again.
enum Dirt { clean, active, stale }

/// The merge rule.
///
/// Rounds run one at a time, so a fetched row is always the server's current
/// version: any version different from the one held is applied, whichever
/// way its updated_at moved. (updated_at is a transaction's START time, so
/// two writes to one row can carry it backwards; "only newer wins" would keep
/// the stale one.) The same version again is a no-op. A row with a recent
/// local write on top gives way only to a strictly newer server version; once
/// that write is [DeltaStore.dirtyFor] old, the server's copy is taken back.
@visibleForTesting
bool shouldApply({
  required int? heldUpd,
  required Dirt dirt,
  required bool? heldLive,
  required int incomingUpd,
  required bool incomingLive,
}) {
  if (heldUpd == null) return true;
  switch (dirt) {
    case Dirt.active:
      return incomingUpd > heldUpd;
    case Dirt.stale:
      return true;
    case Dirt.clean:
      return incomingUpd != heldUpd || heldLive != incomingLive;
  }
}

// ── the engine ──────────────────────────────────────────────────────────────

class RoundResult {
  RoundResult(
      {required this.changed,
      this.signalsChanged = false,
      this.restored = false,
      this.unprobed = const {}});

  /// Keys whose held rows changed.
  final Set<String> changed;
  final bool signalsChanged;
  final bool restored;

  /// Keys the server's probe did not answer (an older probe): the caller
  /// fetches those the old way. Their watermarks were left alone.
  final Set<String> unprobed;

  /// The server tables behind [changed].
  Set<String> get changedTables =>
      {for (final k in changed) DeltaSpec.byKey(k)?.table ?? k};
}

class _Pending {
  _Pending(this.tables, this.loadedOnly, this.signals, this.full);
  Set<String> tables;
  bool loadedOnly;
  bool signals;
  Set<String> full;
  final completer = Completer<RoundResult>();
  void merge(Set<String>? t, bool s, Set<String> f) {
    if (t == null) {
      loadedOnly = true;
    } else {
      tables = {...tables, ...t};
    }
    signals = signals || s;
    full = {...full, ...f};
  }
}

class DeltaSync {
  DeltaSync(AppDatabase db, this.remote,
      {this.overlap = const Duration(minutes: 2),
      this.freshFor = const Duration(seconds: 5),
      Random? random,
      DateTime Function()? localNow,
      int Function()? nowMs})
      : store = DeltaStore(db, nowMs: nowMs),
        _localNow = localNow ?? DateTime.now,
        // Per-install spread for the daily reconcile, 0-2 h, so phones do not
        // all reload together.
        _dailyJitter = Duration(minutes: (random ?? Random()).nextInt(120));

  final DeltaStore store;
  final DeltaRemote remote;
  final Duration overlap;
  final DateTime Function() _localNow;
  final Duration _dailyJitter;

  static const dailyEvery = Duration(hours: 24);
  static const dailyForce = Duration(hours: 36);
  static const pageSize = 1000;
  static const _capMargin = 50;

  /// A list synced this recently is read from the phone without asking the
  /// server again: the round that just ran (and refreshed the screen) was
  /// the ask.
  final Duration freshFor;

  /// Told when a round finds the shop was restored, so every screen can
  /// refresh (the round has already reloaded every list).
  void Function()? onRestored;

  /// Set once the server says it has no probe; callers use the old fetch.
  bool unsupported = false;
  final Set<String> _forceFull = {};

  /// When each key last finished a round, on a monotonic clock.
  final Stopwatch _clock = Stopwatch()..start();
  final Map<String, Duration> _syncedAt = {};

  Future<void> _tail = Future.value();
  final Map<String, _Pending> _waiting = {};

  /// The next round for these keys reloads in full.
  void requestFull(String tenant, [Iterable<String>? tables]) {
    for (final t in tables ?? DeltaSpec.all.map((s) => s.key)) {
      _forceFull.add('$tenant|$t');
    }
  }

  /// Bring [tables] up to date (null: every key already loaded). Requests
  /// made while a round is waiting to start join it; one made while a round
  /// runs gets the next, so a caller always sees changes made before it asked.
  ///
  /// [loaded]: also every key already loaded, besides [tables].
  ///
  /// Throws [DeltaNetError] when the server could not be reached (the phone's
  /// copy is unchanged), [DeltaUnsupported] for a server without the probe,
  /// and anything else for a broken local store.
  Future<RoundResult> sync(String tenant,
      {Set<String>? tables,
      bool loaded = false,
      bool signals = false,
      Set<String> full = const {}}) {
    if (unsupported) {
      return Future.error(const DeltaUnsupported('probe unavailable'));
    }
    final w = _waiting[tenant];
    if (w != null) {
      w.merge(tables, signals, full);
      if (loaded) w.loadedOnly = true;
      return w.completer.future;
    }
    final p = _Pending(tables ?? {}, tables == null || loaded, signals, full);
    _waiting[tenant] = p;
    _tail = _tail.then((_) async {
      // One turn of the event loop, so the screens a refresh invalidates
      // together share this round's single probe.
      await Future<void>.delayed(Duration.zero);
      if (identical(_waiting[tenant], p)) _waiting.remove(tenant);
      try {
        p.completer.complete(await _round(tenant, p));
      } catch (e, st) {
        if (e is DeltaUnsupported && e.reason.contains('not on this server')) {
          unsupported = true;
        }
        p.completer.completeError(e, st);
      }
    });
    return p.completer.future;
  }

  bool _fresh(String tenant, String key, Duration within) {
    final at = _syncedAt['$tenant|$key'];
    return within > Duration.zero && at != null && _clock.elapsed - at < within;
  }

  /// Sync one list and return what the screen shows. Null when the old full
  /// fetch must be used instead: a server with no probe, or a local store
  /// that cannot be read. Throws [DeltaNetError] when the server cannot be
  /// reached; the caller then shows [heldOrNull].
  Future<List<Map<String, dynamic>>?> listOrNull(String tenant, DeltaSpec spec) async {
    if (unsupported) return null;
    try {
      if (!_fresh(tenant, spec.key, freshFor)) {
        final r = await sync(tenant, tables: {spec.key});
        if (r.unprobed.contains(spec.key)) return null;
      }
      final m = (await store.marks(tenant))[spec.key];
      return await store.read(tenant, spec, m);
    } on DeltaUnsupported {
      return null;
    } on DeltaNetError {
      rethrow;
    } catch (e) {
      debugPrint('[delta] ${spec.key}: local copy unreadable, using the full fetch: $e');
      return null;
    }
  }

  /// False when the old full fetch must be used (see [listOrNull]). Throws
  /// [DeltaNetError] when the server cannot be reached.
  Future<bool> syncOne(String tenant, String key) async {
    if (unsupported) return false;
    if (_fresh(tenant, key, freshFor)) return true;
    try {
      final r = await sync(tenant, tables: {key});
      return !r.unprobed.contains(key);
    } on DeltaUnsupported {
      return false;
    } on DeltaNetError {
      rethrow;
    } catch (e) {
      debugPrint('[delta] $key: local copy unusable, using the full fetch: $e');
      return false;
    }
  }

  /// What the phone holds for a list, with no request: for offline. Null
  /// when that copy cannot be trusted as complete (never loaded, forgotten
  /// at a shop switch or sign-out, or rows missing), so the caller never
  /// presents an empty or partial list as real.
  Future<List<Map<String, dynamic>>?> heldOrNull(String tenant, DeltaSpec spec) async {
    try {
      final m = (await store.marks(tenant))[spec.key];
      if (m == null || !await _trusted(tenant, spec, m)) return null;
      return await store.read(tenant, spec, m);
    } catch (e) {
      debugPrint('[delta] ${spec.key}: held copy unreadable: $e');
      return null;
    }
  }

  Future<bool> _trusted(String tenant, DeltaSpec spec, DeltaMark m) async {
    if (m.since == null || m.cols != spec.cols) return false;
    final n = await store.liveCount(tenant, spec.key);
    if ((m.meta?['n'] as num?)?.toInt() != n) return false;
    final mirror = spec.mirror;
    if (mirror != null && await mirror.count(store.db, tenant) < n) return false;
    return true;
  }

  bool _dailyDue(DeltaMark m, int now) {
    final last = m.lastFull;
    if (last == null) return true;
    final age = Duration(microseconds: now - last);
    if (age >= dailyForce) return true;
    if (age < dailyEvery + _dailyJitter) return false;
    // Off-peak by the shop's own day. The phone clock is used only for this,
    // never for a watermark.
    final h = _localNow().hour;
    return h < 10 || h >= 21;
  }

  Future<T> _net<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on DeltaUnsupported {
      rethrow;
    } catch (e) {
      throw DeltaNetError(e);
    }
  }

  /// A different shop from the one this phone last synced: forget its
  /// watermarks so it reloads in full rather than trusting an earlier visit.
  /// Rows are kept per shop, so one shop's rows are never read for another.
  Future<void> _checkShop(String tenant) async {
    final last = await store.activeTenant();
    if (last == tenant) return;
    if (last != null) await store.forgetTenant(tenant);
    await store.setActiveTenant(tenant);
  }

  Future<RoundResult> _round(String tenant, _Pending req) async {
    await _checkShop(tenant);
    var marks = await store.marks(tenant);
    final tables = <String>{
      ...req.tables.where((k) => DeltaSpec.byKey(k) != null),
      if (req.loadedOnly) ...marks.keys.where((k) => DeltaSpec.byKey(k) != null),
    };
    final since = <String, dynamic>{
      for (final k in tables)
        if (marks[k]?.since != null)
          k: k == DeltaSpec.byKey(k)!.table
              ? microsIso(marks[k]!.since!)
              : {'t': DeltaSpec.byKey(k)!.table, 's': microsIso(marks[k]!.since!)},
      if (req.signals) '_signals': true,
    };

    final p = await _net(() => remote.probe(tenant, since));
    final now = serverMicros(p['now']);
    if (now == null) throw DeltaNetError(StateError('probe gave no server time'));
    final answers = (p['t'] as Map?)?.cast<String, dynamic>() ?? const {};

    // A restore puts rows back with the updated_at they had in the file, so
    // no watermark can see it: reload everything.
    final probeMark = marks[DeltaStore._probeKey];
    final restoredAt = serverMicros(p['restored_at']);
    final restored = probeMark != null &&
        (probeMark.meta?['restored_at'] as int?) != restoredAt;
    if (restored) {
      // Every list the phone holds reloads in this round, whoever asked.
      tables.addAll(marks.keys.where((k) => DeltaSpec.byKey(k) != null));
      await store.forgetTenant(tenant, keepProbe: true);
      marks = await store.marks(tenant);
    }

    final changed = <String>{};
    final unprobed = <String>{};

    // 1. Decide per key: full reload, changed rows, or nothing (local reads).
    final fulls = <String>[];
    final deltas = <String>[];
    for (final k in tables) {
      final spec = DeltaSpec.byKey(k)!;
      final m = marks[k];
      final wantFull = req.full.contains(k) ||
          _forceFull.remove('$tenant|$k') ||
          m == null ||
          !await _trusted(tenant, spec, m) ||
          _dailyDue(m, now) ||
          await _needsRefill(tenant, spec, m);
      if (wantFull) {
        fulls.add(k);
        continue;
      }
      final a = (answers[k] as Map?)?.cast<String, dynamic>();
      if (a == null) {
        // An older probe that does not know this table. Never read that as
        // "nothing changed": the caller fetches it the old way.
        unprobed.add(k);
      } else if (spec.hardDelete && a['dx'] == true) {
        // More deletions than the probe lists: reload rather than guess.
        fulls.add(k);
      } else {
        deltas.add(k);
      }
    }

    // 2. Fetch, a few at a time. Nothing is applied until every fetch of the
    // round has come back, so a round that fails part-way changes nothing
    // and moves no watermark.
    final fetched = <String, _Fetched>{};
    final jobs = <Future<void> Function()>[
      for (final k in fulls)
        () async => fetched[k] = await _fetchFull(tenant, DeltaSpec.byKey(k)!),
      for (final k in deltas)
        () async {
          // Any row past the watermark is fetched. (Matching the probe's
          // count and newest stamp against what is held is not enough to
          // skip: two writes to one row can move its updated_at backwards,
          // see [shouldApply], and the counts would still agree.)
          final c = ((answers[k] as Map)['c'] as num?)?.toInt() ?? 0;
          fetched[k] = _Fetched(c > 0
              ? await _pageChanged(tenant, DeltaSpec.byKey(k)!, marks[k]!.since!)
              : const []);
        },
    ];
    await _bounded(jobs, fetchConcurrency);

    // 3. Apply, one key at a time.
    for (final k in fulls) {
      await _applyFull(tenant, DeltaSpec.byKey(k)!, fetched[k]!, now);
      changed.add(k);
      _syncedAt['$tenant|$k'] = _clock.elapsed;
    }
    for (final k in deltas) {
      final spec = DeltaSpec.byKey(k)!;
      final m = marks[k]!;
      final a = (answers[k] as Map).cast<String, dynamic>();
      var moved = false;
      int? heldBack;
      final rows = fetched[k]!.rows;
      if (rows.isNotEmpty) {
        if (await store.apply(tenant, spec, rows) > 0) moved = true;
        heldBack = store.lastHeldBack;
      }
      if (spec.hardDelete && a['d'] is List) {
        if (await store.applyTombstones(tenant, spec, a['d'] as List) > 0) moved = true;
      }
      // Deletions (or rows moving down the list) left a capped list short of
      // what the server's own `limit` would show: reload it in this round,
      // so the screen never shows a short list in between.
      if (moved && await _needsRefill(tenant, spec, m)) {
        await _applyFull(tenant, spec, await _fetchFull(tenant, spec), now);
        changed.add(k);
        _syncedAt['$tenant|$k'] = _clock.elapsed;
        continue;
      }
      if (moved) changed.add(k);
      var next = max(m.since!, _watermark(now));
      // A row a recent local write held back is read again next round.
      if (heldBack != null) next = min(next, heldBack - 1);
      m.since = next;
      m.meta = {...?m.meta, 'n': await store.liveCount(tenant, k)};
      await store.putMark(tenant, k, m);
      _syncedAt['$tenant|$k'] = _clock.elapsed;
    }

    // Dashboard-only tables: refetch the figures when (newest, count) moves.
    var signalsChanged = false;
    final sig = <String, dynamic>{
      for (final t in signalTables)
        if (answers[t] is Map)
          t: [serverMicros((answers[t] as Map)['m']), (answers[t] as Map)['n']],
    };
    final oldSig = (probeMark?.meta?['sig'] as Map?)?.cast<String, dynamic>() ?? {};
    if (req.signals) {
      signalsChanged = probeMark?.meta?['sig'] != null &&
          jsonEncode(sig) != jsonEncode(oldSig);
    }
    await store.putProbeMark(tenant, {
      'restored_at': restoredAt,
      'sig': req.signals ? sig : oldSig,
    });

    if (restored) onRestored?.call();
    return RoundResult(
        changed: changed,
        signalsChanged: signalsChanged,
        restored: restored,
        unprobed: unprobed);
  }

  /// The next round asks for rows with updated_at > this. The server clock
  /// minus the overlap, minus one microsecond so a row stamped exactly at
  /// the boundary is included (the boundary is inclusive; reading a row
  /// twice is harmless, the merge is idempotent).
  int _watermark(int serverNow) => serverNow - overlap.inMicroseconds - 1;

  /// Deletions have eaten into a capped list: the rows just past the cap are
  /// not held, so the list would come up short. Reload it.
  Future<bool> _needsRefill(String tenant, DeltaSpec spec, DeltaMark m) async {
    if (!spec.refills || m.boundary == null) return false;
    final n = await store.liveAbove(tenant, spec.key, m.boundary);
    return n < spec.limit! && n < (m.complete0 ?? 0);
  }

  Future<List<Map<String, dynamic>>> _pageChanged(
      String tenant, DeltaSpec spec, int since) async {
    final out = <Map<String, dynamic>>[];
    String? afterUpd, afterId;
    while (true) {
      final page = await _net(() => remote.changed(spec, tenant, microsIso(since),
          afterUpd: afterUpd, afterId: afterId, limit: pageSize));
      out.addAll(page);
      if (page.length < pageSize) break;
      final last = page.last;
      final u = serverMicros(last['updated_at']);
      if (u == null || last['id'] == null) break;
      afterUpd = microsIso(u);
      afterId = last['id'].toString();
    }
    return out;
  }

  Future<_Fetched> _fetchFull(String tenant, DeltaSpec spec) async {
    final rows = <Map<String, dynamic>>[];
    int? boundary;
    if (spec.limit != null) {
      // A screen list takes a margin past its cap so a few deletions do not
      // leave it short; the offline cache takes exactly what the old pull did.
      final want = spec.limit! + (spec.refills ? _capMargin : 0);
      rows.addAll(await _net(() => remote.full(spec, tenant, limit: want)));
      if (spec.refills && rows.length >= want) {
        boundary = serverMicros(rows.last[spec.sortCol]) ?? DeltaStore.maxSort - 1;
      }
    } else {
      String? after;
      while (true) {
        final page = await _net(
            () => remote.full(spec, tenant, afterId: after, limit: pageSize));
        rows.addAll(page);
        if (page.length < pageSize || page.last['id'] == null) break;
        after = page.last['id'].toString();
      }
    }
    return _Fetched(rows, boundary: boundary);
  }

  Future<void> _applyFull(String tenant, DeltaSpec spec, _Fetched f, int now) async {
    await store.apply(tenant, spec, f.rows, snapshot: true);
    await store.putMark(
        tenant,
        spec.key,
        DeltaMark(
          since: _watermark(now),
          lastFull: now,
          cols: spec.cols,
          boundary: f.boundary,
          complete0:
              f.boundary == null ? null : await store.liveAbove(tenant, spec.key, f.boundary),
          meta: {'n': await store.liveCount(tenant, spec.key)},
        ));
  }

  /// How many tables a round fetches at once: a first download of 22 tables
  /// is a few seconds, not 22 requests one after another, without sending a
  /// small database a burst.
  static const fetchConcurrency = 4;

  static Future<void> _bounded(List<Future<void> Function()> jobs, int n) async {
    var next = 0;
    Future<void> worker() async {
      while (next < jobs.length) {
        await jobs[next++]();
      }
    }

    await Future.wait([for (var i = 0; i < min(n, jobs.length); i++) worker()]);
  }
}

class _Fetched {
  const _Fetched(this.rows, {this.boundary});
  final List<Map<String, dynamic>> rows;
  final int? boundary;
}

/// One engine for the app's life. Never invalidated: it holds the queue.
final deltaSyncProvider = Provider<DeltaSync>((ref) {
  return DeltaSync(ref.watch(databaseProvider), SupabaseDeltaRemote());
});
