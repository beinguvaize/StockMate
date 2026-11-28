// A fake server for the delta sync tests: rows with a server clock the test
// moves by hand, answering phone_sync_probe (v2, or v1 when [FakeServer.v1]),
// the changed-rows query and the full query as PostgREST would. Every request
// and row is counted.

import 'dart:math';

import 'package:mobile_app/core/database/delta_sync.dart';

const t = 'T1';
const t2 = 'T2';

class FakeServer implements DeltaRemote {
  /// Server clock, microseconds. Starts 28 Nov 2026 10:00 UTC.
  int now = DateTime.utc(2026, 11, 28, 10).microsecondsSinceEpoch;
  int? restoredAt;

  /// Answer like the first probe (20261201): only these four tables, no
  /// tombstones, no {"t","s"} keys.
  bool v1 = false;
  final Map<String, Map<String, Map<String, dynamic>>> tables = {};

  /// Hard deletes: table -> [(id, deleted_at)].
  final Map<String, List<(String, int)>> tombstones = {};

  static const v2Tables = {
    'sales', 'clients', 'products', 'expenses', 'suppliers', 'invoices', 'business_profile',
    'purchases', 'day_book', 'client_payments', 'employees', 'inventory_locations',
    'inventory_balances', 'product_batches', 'vehicles', 'route_stops', 'purchase_returns', 'users'
  };
  static const hardTables = {
    'business_profile', 'client_payments', 'day_book', 'inventory_balances',
    'product_batches', 'purchase_returns', 'route_stops', 'users'
  };

  /// A real DELETE on a table with no soft delete: the row goes, the trigger
  /// records a tombstone.
  void hardDelete(String table, String id) {
    _t(table).remove(id);
    tombstones.putIfAbsent(table, () => []).add((id, now));
  }
  int requests = 0, rows = 0, fulls = 0, deltas = 0, probes = 0;

  void tick(Duration d) => now += d.inMicroseconds;

  Map<String, Map<String, dynamic>> _t(String table) => tables.putIfAbsent(table, () => {});

  /// Write a row as the database would: updated_at = the server clock, unless
  /// [at] gives an older transaction start (a late commit).
  void write(String table, String id, Map<String, dynamic> fields,
      {String tenant = t, int? at, bool delete = false}) {
    final old = _t(table)[id];
    final row = <String, dynamic>{
      ...?old,
      'id': id,
      'tenant_id': tenant,
      'created_at': old?['created_at'] ?? microsIso(at ?? now),
      ...fields,
      'updated_at': microsIso(at ?? now),
      if (delete) 'deleted_at': microsIso(at ?? now),
    };
    _t(table)[id] = row;
  }

  int _u(Map<String, dynamic> r) => serverMicros(r['updated_at'])!;

  Iterable<Map<String, dynamic>> _of(String table, String tenant) =>
      _t(table).values.where((r) => r['tenant_id'] == tenant);

  @override
  Future<Map<String, dynamic>> probe(String tenantId, Map<String, dynamic> since) async {
    requests++;
    probes++;
    final out = <String, dynamic>{};
    for (final e in since.entries) {
      if (e.key == '_signals') continue;
      String table;
      int from;
      if (e.value is Map) {
        if (v1) continue;
        table = (e.value as Map)['t'] as String;
        from = serverMicros((e.value as Map)['s'])!;
      } else {
        table = e.key;
        from = serverMicros(e.value)!;
      }
      final allowed = v1 ? const {'sales', 'clients', 'products', 'expenses'} : v2Tables;
      if (!allowed.contains(table)) continue;
      final rs = _of(table, tenantId).toList();
      out[e.key] = {
        'c': min(1000, rs.where((r) => _u(r) > from).length),
        'm': rs.isEmpty ? null : microsIso(rs.map(_u).reduce(max)),
        if (!v1 && hardTables.contains(table))
          'd': [
            for (final t in tombstones[table] ?? const <(String, int)>[])
              if (t.$2 > from) [t.$1, microsIso(t.$2)]
          ],
        if (!v1 && hardTables.contains(table)) 'dx': false,
      };
    }
    if (since.containsKey('_signals')) {
      for (final s in signalTables) {
        final rs = _of(s, tenantId).toList();
        out[s] = {'m': rs.isEmpty ? null : microsIso(rs.map(_u).reduce(max)), 'n': rs.length};
      }
    }
    return {
      'now': microsIso(now),
      'restored_at': restoredAt == null ? null : microsIso(restoredAt!),
      't': out,
    };
  }

  List<Map<String, dynamic>> _page(List<Map<String, dynamic>> l, int from, int to) {
    final page = l.skip(from).take(to - from + 1).map((r) => Map<String, dynamic>.from(r)).toList();
    requests++;
    rows += page.length;
    return page;
  }

  @override
  Future<List<Map<String, dynamic>>> changed(
      DeltaSpec spec, String tenantId, String sinceIso, int from, int to) async {
    deltas++;
    final s = serverMicros(sinceIso)!;
    final l = _of(spec.table, tenantId).where((r) => _u(r) > s).toList()
      ..sort((a, b) {
        final c = _u(a).compareTo(_u(b));
        return c != 0 ? c : (a['id'] as String).compareTo(b['id'] as String);
      });
    return _page(l, from, to);
  }

  @override
  Future<List<Map<String, dynamic>>> full(
      DeltaSpec spec, String tenantId, int from, int to) async {
    fulls++;
    final l = _of(spec.table, tenantId).where(spec.isLive).toList();
    if (spec.sortCol != null) {
      l.sort((a, b) => serverMicros(b[spec.sortCol])!.compareTo(serverMicros(a[spec.sortCol])!));
    } else {
      l.sort((a, b) => (a['id'] as String).compareTo(b['id'] as String));
    }
    return _page(l, from, to);
  }
}

