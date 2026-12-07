// A tiny in-memory PostgREST behind a SupabaseClient, for counting the
// requests a screen makes and feeding every path the same rows.
//
// Understands the filters the dashboard sends: eq / gte / gt / lt / lte /
// is.null, select=<columns>, limit and order (order is ignored: the tests sum
// figures, they do not read positions). Every request is recorded.

import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

class FakePostgrest {
  FakePostgrest(this.tables, {this.latency = Duration.zero});

  /// table -> rows.
  final Map<String, List<Map<String, dynamic>>> tables;

  /// RPC name -> answer.
  final rpcs = <String, Object?>{};

  /// Tables whose reads answer 500.
  final failing = <String>{};

  final Duration latency;

  /// Every request, as "GET table?query" (query parameters sorted).
  final requests = <String>[];

  int inFlight = 0;
  int maxInFlight = 0;

  late final SupabaseClient client = SupabaseClient(
    'http://fake.local',
    'anon',
    httpClient: MockClient(handle),
    authOptions: const AuthClientOptions(autoRefreshToken: false),
  );

  /// Requests that were sent more than once.
  List<String> get duplicates {
    final seen = <String>{};
    return [for (final r in requests) if (!seen.add(r)) r];
  }

  Future<http.Response> handle(http.Request req) async {
    final seg = req.url.pathSegments;
    final table = seg.last;
    final params = req.url.queryParametersAll;
    final keys = params.keys.toList()..sort();
    final key = '${req.method} ${seg.contains('rpc') ? 'rpc/' : ''}$table?'
        '${[for (final k in keys) for (final v in params[k]!) '$k=$v'].join('&')}'
        '${req.body.isEmpty ? '' : ' ${req.body}'}';
    requests.add(key);
    inFlight++;
    if (inFlight > maxInFlight) maxInFlight = inFlight;
    try {
      if (latency > Duration.zero) await Future<void>.delayed(latency);
      if (seg.contains('rpc')) {
        return _json(req, rpcs[table]);
      }
      if (failing.contains(table)) {
        return http.Response('{"message":"boom"}', 500,
            request: req, headers: {'content-type': 'application/json'});
      }
      var rows = (tables[table] ?? const []).where((r) => _matches(r, params));
      final limit = int.tryParse(params['limit']?.first ?? '');
      if (limit != null) rows = rows.take(limit);
      final select = params['select']?.first ?? '*';
      return _json(req, [for (final r in rows) _project(r, select)]);
    } finally {
      inFlight--;
    }
  }

  static http.Response _json(http.Request req, Object? body) => http.Response(
      jsonEncode(body), 200,
      request: req,
      headers: {'content-type': 'application/json; charset=utf-8'});

  static Map<String, dynamic> _project(Map<String, dynamic> r, String select) {
    if (select.trim() == '*') return r;
    final cols = select.split(',').map((c) => c.trim().replaceAll('"', ''));
    return {for (final c in cols) c: r[c]};
  }

  static const _notFilters = {'select', 'limit', 'order', 'offset'};

  static bool _matches(Map<String, dynamic> r, Map<String, List<String>> params) {
    for (final e in params.entries) {
      if (_notFilters.contains(e.key)) continue;
      for (final f in e.value) {
        final dot = f.indexOf('.');
        final op = f.substring(0, dot);
        final arg = f.substring(dot + 1);
        final v = r[e.key];
        final s = v?.toString();
        switch (op) {
          case 'is':
            if (arg == 'null' && v != null) return false;
          case 'not':
            if (arg == 'is.null' && v == null) return false;
          case 'eq':
            if (s != arg) return false;
          case 'gte':
            if (s == null || s.compareTo(arg) < 0) return false;
          case 'gt':
            if (s == null || s.compareTo(arg) <= 0) return false;
          case 'lt':
            if (s == null || s.compareTo(arg) >= 0) return false;
          case 'lte':
            if (s == null || s.compareTo(arg) > 0) return false;
          default:
            throw UnsupportedError('filter $op');
        }
      }
    }
    return true;
  }
}
