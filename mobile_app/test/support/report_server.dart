// A stand-in server for the report screens: table reads are answered from
// [tables], filtered by the date asked for, and every date range asked for is
// noted.

import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

final tables = <String, List<Map<String, dynamic>>>{};

/// 'sales gte.2026-03-02 lte.2026-03-31', 'get_gstr1_outward 2026-03-01 2026-03-31'.
final asked = <String>{};

/// A table read this answers true for fails.
bool Function(Uri url)? failRead;

/// The most rows one answer holds, as on the real server.
int serverCap = 1000;

const owner = TenantContext(
  userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
  tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
);

Future<void> initReportServer() => Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient((r) async {
        final name = r.url.pathSegments.last;
        http.Response json(Object body, [int code = 200]) => http.Response(
            jsonEncode(body), code,
            request: r, headers: {'content-type': 'application/json'});
        if (r.url.path.contains('/rpc/')) {
          final p = r.body.isEmpty ? const {} : jsonDecode(r.body) as Map;
          if (p['p_from'] != null) asked.add('$name ${p['p_from']} ${p['p_to']}');
          return json({'message': 'not here'}, 404);
        }
        if (failRead?.call(r.url) ?? false) return json({'message': 'no answer'}, 400);
        final dates = r.url.queryParametersAll['date'] ?? const <String>[];
        if (dates.isNotEmpty) asked.add('$name ${dates.join(' ')}');
        var rows = tables[name] ?? const <Map<String, dynamic>>[];
        for (final f in dates) {
          final v = f.substring(4);
          rows = [
            for (final row in rows)
              if (f.startsWith('gte.')
                  ? '${row['date']}'.compareTo(v) >= 0
                  : '${row['date']}'.compareTo(v) <= 0)
                row
          ];
        }
        final offset = int.tryParse(r.url.queryParameters['offset'] ?? '') ?? 0;
        final limit = int.tryParse(r.url.queryParameters['limit'] ?? '') ?? 1000;
        return json(rows.skip(offset).take(limit < serverCap ? limit : serverCap).toList());
      }),
      authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
