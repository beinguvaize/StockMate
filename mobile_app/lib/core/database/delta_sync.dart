// Delta sync: the phone fetches only the rows that changed.
//
// Every open phone used to re-download its sales (500 rows), products, clients
// and the dashboard figures every 60 s, about 5 s of database time per phone
// per round, suspected behind the 24 and 27 Nov production stalls. Now:
//
//  1. One cheap call, phone_sync_probe, asks per table "how many rows have
//     updated_at after my watermark, and what is the newest updated_at?". It
//     also returns the server clock and the shop's last restore.
//  2. Only a table whose answer differs from what the phone holds is fetched,
//     and only its rows with updated_at > watermark, soft-deleted ones
//     included so deletions arrive, with just the columns the phone reads.
//  3. The rows are merged into sync_rows (or the products table) by the
//     row's server updated_at: an older copy never replaces a newer one, and
//     a row the phone changed locally is kept until the server has a newer one.
//
// Watermarks are the SERVER clock (probe "now" minus [DeltaSync.overlap]),
// never the phone's, so a phone with a wrong clock syncs correctly. The
// overlap re-reads a short window so a transaction that started before the
// watermark but committed after it is still picked up.
//
// A full reload still happens on the first round for a shop (sign-in, shop
// switch, an app update that changes the local schema or a column list), on
// pull-to-refresh, after a restore of the shop, when deletions have eaten into
// a capped list, and once a day as a safety net (off-peak, jittered).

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
      this.liveGt})
      : _key = key;

  /// The server table.
  final String table;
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

  /// Only the columns the phone reads, plus updated_at and deleted_at, which
  /// the merge needs. If the server lacks one (dev and production differ),
  /// the remote falls back to `*` for that table rather than failing.
  final String cols;

  /// The list's newest-first key; null = no server-side cap (clients and
  /// products are held whole).
  final String? sortCol;

  /// The screen shows this many, newest first (the old `.limit()`).
  final int? limit;

  static const sales = DeltaSpec(
    'sales',
    'id,tenant_id,shopId,customerInfo,paymentMethod,paymentStatus,routeId,'
        'items,subtotal,discount,tax,totalAmount,paidAmount,amount_received,'
        'date,status,created_at,sold_at,invoice_id,voided_at,updated_at,deleted_at',
    sortCol: 'created_at',
    limit: 500,
  );
  static const clients = DeltaSpec(
    'clients',
    'id,tenant_id,name,contact,phone,email,address,balance,outstanding_balance,'
        'credit_limit,gst_no,gstin,billing_address,shipping_address,state,'
        'state_code,pin_code,client_type,price_tier,credit_days,created_at,'
        'updated_at,deleted_at',
  );
  static const products = DeltaSpec(
    'products',
    'id,tenant_id,name,sku,category,unit,secondary_unit,conversion_factor,'
        'costPrice,sellingPrice,stock,taxRate,cess_rate,hsn_code,image,'
        'lowStockThreshold,product_type,updated_at,deleted_at',
    mirror: productsMirror,
  );
  static const expenses = DeltaSpec(
    'expenses',
    'id,tenant_id,category,amount,note,date,route_id,created_at,split_type,'
        'payment_method,gst_rate,gst_amount,vendor_gstin,location_id,'
        'exclude_from_pl,updated_at,deleted_at',
    sortCol: 'created_at',
    limit: 100,
  );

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

/// The server has no phone_sync_probe yet (production before the migration).
/// Callers fall back to the old full fetch.
class DeltaUnsupported implements Exception {
  const DeltaUnsupported(this.reason);
  final String reason;
  @override
  String toString() => 'DeltaUnsupported: $reason';
}

abstract class DeltaRemote {
  Future<Map<String, dynamic>> probe(String tenantId, Map<String, dynamic> since);

  /// Rows with updated_at > [sinceIso], deleted included, oldest change first.
  Future<List<Map<String, dynamic>>> changed(
      DeltaSpec spec, String tenantId, String sinceIso, int from, int to);

  /// Live rows: newest [DeltaSpec.sortCol] first when capped, else by id.
  Future<List<Map<String, dynamic>>> full(
      DeltaSpec spec, String tenantId, int from, int to);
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
      return Map<String, dynamic>.from(r as Map);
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
          DeltaSpec spec, String tenantId, String sinceIso, int from, int to) =>
      _withCols(
          spec,
          (cols) => supabase
              .from(spec.table)
              .select(cols)
              .eq('tenant_id', tenantId)
              .gt('updated_at', sinceIso)
              .order('updated_at', ascending: true)
              .order('id', ascending: true)
              .range(from, to));

  @override
  Future<List<Map<String, dynamic>>> full(
          DeltaSpec spec, String tenantId, int from, int to) =>
      _withCols(spec, (cols) {
        var q = supabase
            .from(spec.table)
            .select(cols)
            .eq('tenant_id', tenantId)
            .isFilter('deleted_at', null);
        if (spec.liveGt != null) q = q.gt(spec.liveGt!.$1, spec.liveGt!.$2);
        return spec.sortCol != null
            ? q.order(spec.sortCol!, ascending: false).range(from, to)
            : q.order('id', ascending: true).range(from, to);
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
  DeltaStore(this.db);
  final AppDatabase db;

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

  Future<DeltaMark?> probeMark(String tenant) async => (await marks(tenant))[_probeKey];
  Future<void> putProbeMark(String tenant, Map<String, dynamic> meta) =>
      putMark(tenant, _probeKey, DeltaMark(meta: meta));

  /// Forget the watermarks so the next round reloads in full. The rows stay
  /// readable until the reload replaces them.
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

  /// Rows held with updated_at > [since]: (count, newest). Compared with the
  /// probe's answer to decide whether a fetch is needed at all.
  Future<(int, int?)> windowStats(String tenant, String tbl, int since) async {
    final r = await db.customSelect(
        'SELECT count(*) AS n, max(upd) AS m FROM sync_rows '
        'WHERE tenant_id = ? AND tbl = ? AND upd > ?',
        variables: [
          Variable.withString(tenant),
          Variable.withString(tbl),
          Variable.withInt(since),
        ]).getSingle();
    return (r.read<int>('n'), r.readNullable<int>('m'));
  }

  Future<int> liveAbove(String tenant, String tbl, int? boundary) async {
    final r = await db.customSelect(
        'SELECT count(*) AS n FROM sync_rows '
        'WHERE tenant_id = ? AND tbl = ? AND live = 1 AND sort > ?',
        variables: [
          Variable.withString(tenant),
          Variable.withString(tbl),
          Variable.withInt(boundary ?? _minSort),
        ]).getSingle();
    return r.read<int>('n');
  }

  static const _minSort = -(1 << 62);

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
  /// newer version than the one it was made on.
  Future<void> markDirty(String tenant, String tbl, String id) async {
    try {
      await db.customStatement(
          'UPDATE sync_rows SET dirty = 1 WHERE tenant_id = ? AND tbl = ? AND id = ?',
          [tenant, tbl, id]);
    } catch (e) {
      // A cache flag, not the user's data: the write itself already landed.
      debugPrint('[delta] markDirty $tbl/$id failed: $e');
    }
  }

  /// Merge server rows. Returns how many changed what the phone holds.
  ///
  /// [snapshot]: these are ALL the live rows (a full reload), so rows held but
  /// absent are gone from the server -- dropped, unless a local write is on
  /// them. A capped offline cache (newest 500) keeps its older rows, as the
  /// old full pull did.
  Future<int> apply(String tenant, DeltaSpec spec, List<Map<String, dynamic>> rows,
      {bool snapshot = false}) async {
    var changed = 0;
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
        if (!shouldApply(heldUpd: h?.$1, heldDirty: h?.$2 ?? false, heldLive: h?.$3,
            incomingUpd: upd, incomingLive: live)) {
          continue;
        }
        changed++;
        await db.customStatement(
            'INSERT OR REPLACE INTO sync_rows (tenant_id, tbl, id, upd, sort, live, dirty, json) '
            'VALUES (?, ?, ?, ?, ?, ?, 0, ?)',
            [tenant, spec.key, id, upd,
              spec.sortCol == null ? 0 : (serverMicros(row[spec.sortCol]) ?? 0),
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
          if (seen.contains(e.key) || e.value.$2) continue;
          if (e.value.$3) changed++;
          await _drop(tenant, spec, e.key);
        }
      }
    });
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
        if (h == null || h.$3) changed++;
        await _drop(tenant, spec, id);
      }
    });
    return changed;
  }

  Future<Map<String, (int, bool, bool)>> _held(String tenant, String key) async => {
        for (final r in await db.customSelect(
            'SELECT id, upd, dirty, live FROM sync_rows WHERE tenant_id = ? AND tbl = ?',
            variables: [Variable.withString(tenant), Variable.withString(key)]).get())
          r.read<String>('id'):
              (r.read<int>('upd'), r.read<int>('dirty') == 1, r.read<int>('live') == 1),
      };

  Future<void> _drop(String tenant, DeltaSpec spec, String id) async {
    await db.customStatement(
        'DELETE FROM sync_rows WHERE tenant_id = ? AND tbl = ? AND id = ?',
        [tenant, spec.key, id]);
    await spec.mirror?.remove(db, id, tenant);
  }
}

/// The merge rule. A copy older than the one held never wins; the same
/// version is a no-op; a row with a local write on top only gives way to a
/// strictly newer server version.
@visibleForTesting
bool shouldApply({
  required int? heldUpd,
  required bool heldDirty,
  required bool? heldLive,
  required int incomingUpd,
  required bool incomingLive,
}) {
  if (heldUpd == null) return true;
  if (incomingUpd < heldUpd) return false;
  if (incomingUpd == heldUpd) return !heldDirty && heldLive != incomingLive;
  return true;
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
      Random? random,
      DateTime Function()? localNow})
      : store = DeltaStore(db),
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
  static const _fullPage = 1000;
  static const _capMargin = 50;

  /// Told when a round finds the shop was restored, so every screen can
  /// refresh (the round has already reloaded every list).
  void Function()? onRestored;

  /// Set once the server says it has no probe; callers use the old fetch.
  bool unsupported = false;
  final Set<String> _forceFull = {};

  Future<void> _tail = Future.value();
  final Map<String, _Pending> _waiting = {};

  /// Pull-to-refresh: the next round for these tables reloads in full.
  void requestFull(String tenant, [Iterable<String>? tables]) {
    for (final t in tables ?? DeltaSpec.all.map((s) => s.key)) {
      _forceFull.add('$tenant|$t');
    }
  }

  /// Bring [tables] up to date (null: every table already loaded). Requests
  /// made while a round is waiting to start join it; one made while a round
  /// runs gets the next, so a caller always sees changes made before it asked.
  ///
  /// [loaded]: also every table already loaded, besides [tables].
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

  /// Sync one table and return what the screen shows. Null when the server
  /// has no probe (caller uses its old full fetch). Throws when offline.
  Future<List<Map<String, dynamic>>?> listOrNull(String tenant, DeltaSpec spec) async {
    if (!await syncOne(tenant, spec.key)) return null;
    final m = (await store.marks(tenant))[spec.key];
    return store.read(tenant, spec, m);
  }

  /// False when the server has no probe (or not for this key). Throws when
  /// offline.
  Future<bool> syncOne(String tenant, String key) async {
    if (unsupported) return false;
    try {
      final r = await sync(tenant, tables: {key});
      return !r.unprobed.contains(key);
    } on DeltaUnsupported {
      return false;
    }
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

  Future<RoundResult> _round(String tenant, _Pending req) async {
    var marks = await store.marks(tenant);
    final tables = <String>{
      ...req.tables,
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

    final p = await remote.probe(tenant, since);
    final now = serverMicros(p['now']);
    if (now == null) throw StateError('probe gave no server time');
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
    for (final k in tables) {
      final spec = DeltaSpec.byKey(k)!;
      final m = marks[k];
      final wantFull = req.full.contains(k) ||
          _forceFull.remove('$tenant|$k') ||
          m == null ||
          m.since == null ||
          m.cols != spec.cols ||
          _dailyDue(m, now) ||
          await _needsRefill(tenant, spec, m);
      if (wantFull) {
        await _fullLoad(tenant, spec, now);
        changed.add(k);
        continue;
      }
      final a = (answers[k] as Map?)?.cast<String, dynamic>();
      if (a == null) {
        // An older probe that does not know this table. Never read that as
        // "nothing changed": the caller fetches it the old way.
        unprobed.add(k);
        continue;
      }
      if (spec.hardDelete && a['dx'] == true) {
        // More deletions than the probe lists: reload rather than guess.
        await _fullLoad(tenant, spec, now);
        changed.add(k);
        continue;
      }
      final c = (a['c'] as num?)?.toInt() ?? 0;
      final serverMax = serverMicros(a['m']);
      var moved = false;
      if (c > 0) {
        final (n, localMax) = await store.windowStats(tenant, k, m.since!);
        if (n != c || localMax != serverMax) {
          final rows = await _pageChanged(tenant, spec, m.since!);
          if (await store.apply(tenant, spec, rows) > 0) moved = true;
        }
      }
      if (spec.hardDelete && a['d'] is List) {
        if (await store.applyTombstones(tenant, spec, a['d'] as List) > 0) moved = true;
      }
      if (moved) changed.add(k);
      m.since = max(m.since!, now - overlap.inMicroseconds);
      await store.putMark(tenant, k, m);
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
    for (var from = 0;; from += _fullPage) {
      final page =
          await remote.changed(spec, tenant, microsIso(since), from, from + _fullPage - 1);
      out.addAll(page);
      if (page.length < _fullPage) break;
    }
    return out;
  }

  Future<void> _fullLoad(String tenant, DeltaSpec spec, int now) async {
    final rows = <Map<String, dynamic>>[];
    int? boundary;
    if (spec.limit != null) {
      // A screen list takes a margin past its cap so a few deletions do not
      // leave it short; the offline cache takes exactly what the old pull did.
      final want = spec.limit! + (spec.refills ? _capMargin : 0);
      rows.addAll(await remote.full(spec, tenant, 0, want - 1));
      if (spec.refills && rows.length >= want) {
        boundary = serverMicros(rows.last[spec.sortCol]) ?? 0;
      }
    } else {
      for (var from = 0;; from += _fullPage) {
        final page = await remote.full(spec, tenant, from, from + _fullPage - 1);
        rows.addAll(page);
        if (page.length < _fullPage) break;
      }
    }
    await store.apply(tenant, spec, rows, snapshot: true);
    await store.putMark(
        tenant,
        spec.key,
        DeltaMark(
          since: now - overlap.inMicroseconds,
          lastFull: now,
          cols: spec.cols,
          boundary: boundary,
          complete0: boundary == null ? null : await store.liveAbove(tenant, spec.key, boundary),
        ));
  }
}

/// One engine for the app's life. Never invalidated: it holds the queue.
final deltaSyncProvider = Provider<DeltaSync>((ref) {
  return DeltaSync(ref.watch(databaseProvider), SupabaseDeltaRemote());
});
