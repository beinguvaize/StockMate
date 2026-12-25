// A server without sale_gst_way: the return form has its answer as soon as the
// bill is read. It does not wait for the earlier returns, which it then has no
// use for.

import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/features/returns/presentation/sales_return_form_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'support/report_server.dart' show owner;

bool _hasWay = false;
bool _billFails = false;
late Completer<void> _returns;

void main() {
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
      url: 'http://fake.local',
      anonKey: 'anon',
      httpClient: MockClient((r) async {
        http.Response json(Object? body, [int code = 200]) => http.Response(
            jsonEncode(body), code,
            request: r, headers: {'content-type': 'application/json'});
        switch (r.url.pathSegments.last) {
          case 'sale_gst_way':
            return _hasWay
                ? json(null)
                : json({'code': 'PGRST202', 'message': 'no function'}, 404);
          case 'sales':
            return _billFails
                ? json({'message': 'no answer'}, 400)
                : json([
                    {'gst_after_discount': true, 'discount': 5, 'items': const []}
                  ]);
          default:
            await _returns.future;
            return json(const []);
        }
      }),
      authOptions: const FlutterAuthClientOptions(
          autoRefreshToken: false, detectSessionInUri: false),
      debug: false,
    );
  });
  setUp(() {
    _hasWay = _billFails = false;
    _returns = Completer();
  });

  Future<ReturnBillAnswer> ask() {
    final c = ProviderContainer(
        overrides: [tenantContextProvider.overrideWith((ref) async => owner)]);
    addTearDown(c.dispose);
    return c.read(returnBillReaderProvider)('S1');
  }

  test('the answer does not wait for the earlier returns', () async {
    final a = await ask().timeout(const Duration(seconds: 2));
    expect(a.bill?['discount'], 5);
    expect(a.known, isNull);
    expect(a.failed, isFalse);
    _returns.complete();
  });

  test('a bill that could not be read is still said', () async {
    _billFails = true;
    final a = await ask().timeout(const Duration(seconds: 2));
    expect(a.bill, isNull);
    expect(a.failed, isTrue);
    _returns.complete();
  });

  test('with the function the earlier returns are waited for', () async {
    _hasWay = true;
    var done = false;
    final a = ask().whenComplete(() => done = true);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(done, isFalse);
    _returns.complete();
    await a;
  });
}
