// "Issue GST invoice" for a walk-in bill: the client is added first, then the
// invoice is asked for. A refused invoice must not leave them behind. The real
// screen, on a played server.
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/sync/sync_ui.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoice_detail_screen.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart'
    show billFulfillmentProvider;
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'shop_sync_settings_test.dart' show ctxFor;
import 'support/fake_sync_transport.dart';

final clients = <String, Map<String, dynamic>>{};
final answers = <Object>[]; // what convert_sale_to_invoice says, in turn
final asked = <String?>[]; // the client each call named
bool refuseDelete = false;

http.Response _json(Object? b, http.Request r, [int s = 200]) => http.Response(jsonEncode(b), s,
    request: r, headers: {'content-type': 'application/json'});

Future<http.Response> _server(http.Request r) async {
  final table = r.url.path.split('/').last;
  if (table == 'convert_sale_to_invoice') {
    asked.add((jsonDecode(r.body) as Map)['p_client_id'] as String?);
    final a = answers.removeAt(0);
    if (a is Exception) throw a;
    final refused = (a as Map).containsKey('code');
    return _json(a, r, refused ? 400 : 200);
  }
  if (table == 'clients' && r.method == 'POST') {
    final row = Map<String, dynamic>.from(jsonDecode(r.body) as Map);
    clients[row['id'] as String] = row;
    return _json({'id': row['id']}, r, 201); // maybeSingle() after an insert asks for one object
  }
  if (table == 'clients' && r.method == 'PATCH') {
    if (refuseDelete) return _json({'code': '42501', 'message': 'not allowed'}, r, 403);
    final id = r.url.queryParameters['id']!.substring(3);
    clients[id]!.addAll(Map<String, dynamic>.from(jsonDecode(r.body) as Map));
    return _json([{'id': id}], r);
  }
  return _json(<Object>[], r);
}

const _voided = {
  'code': '22023',
  'hint': 'BILL_IS_VOIDED',
  'message': 'This bill was voided, so a GST invoice cannot be made for it.',
};
const _made = {'id': 'i', 'invoice_number': 'INV/2026-27/0001'};
const _offer = 'Issue a tax invoice for this sale';

List<Map<String, dynamic>> listed() =>
    [for (final c in clients.values) if (c['deleted_at'] == null) c];

void main() {
  late AppDatabase db;
  late SyncService svc;
  setUpAll(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    GoogleFonts.config.allowRuntimeFetching = false;
    SharedPreferences.setMockInitialValues({});
    await Supabase.initialize(
        url: 'http://fake.local',
        anonKey: 'anon',
        httpClient: MockClient(_server),
        authOptions: const FlutterAuthClientOptions(autoRefreshToken: false, detectSessionInUri: false),
        debug: false);
    String part(Map<String, Object> m) => base64Url.encode(utf8.encode(jsonEncode(m))).replaceAll('=', '');
    await Supabase.instance.client.auth.setInitialSession(jsonEncode({
      'access_token': '${part({'alg': 'none'})}.${part({'sub': 'u1', 'exp': 4102444800})}.x',
      'token_type': 'bearer',
      'refresh_token': 'r',
      'expires_in': 3600,
      'expires_at': 4102444800,
      'user': {
        'id': 'u1', 'aud': 'a', 'app_metadata': <String, Object>{},
        'user_metadata': <String, Object>{}, 'created_at': '2026-01-01T00:00:00Z',
      },
    }));
  });
  setUp(() {
    clients.clear();
    answers.clear();
    asked.clear();
    refuseDelete = false;
    db = AppDatabase.connect(NativeDatabase.memory());
    svc = SyncService(db, transport: FakeSyncTransport(online: true), autoStart: false);
  });
  tearDown(() => svc.dispose());

  Future<void> pumps(WidgetTester t) async {
    for (var i = 0; i < 8; i++) {
      await t.pump(const Duration(milliseconds: 200));
    }
  }

  Future<void> show(WidgetTester t, Invoice bill) async {
    t.view.physicalSize = const Size(900, 3000);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        tenantContextProvider.overrideWith((ref) async => ctxFor(['OWNER'])),
        databaseProvider.overrideWithValue(db),
        syncServiceProvider.overrideWithValue(svc),
        waitingBillIdsProvider.overrideWith((ref) => Stream.value(const <String>{})),
        businessProfileProvider.overrideWith((ref) async => null),
        clientsProvider.overrideWith((ref) async => const []),
        billFulfillmentProvider.overrideWith((ref, id) async => null),
      ],
      child: MaterialApp(home: Builder(builder: (context) => Scaffold(
        body: TextButton(
          onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => InvoiceDetailScreen(invoice: bill))),
          child: const Text('open'),
        ),
      ))),
    ));
    await t.tap(find.text('open'));
    await pumps(t);
  }

  Future<void> issue(WidgetTester t) async {
    await t.tap(find.text(_offer));
    await pumps(t);
    final fields = find.byType(TextField);
    await t.enterText(fields.at(0), 'New Buyer');
    await t.enterText(fields.at(1), '32ABCDE1234F1Z5');
    await t.tap(find.text('Issue invoice'));
    await pumps(t);
  }

  Future<void> close(WidgetTester t) async {
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 10));
  }

  Invoice walkIn(String id, {String? clientId}) => Invoice(
      id: id, clientId: clientId, grandTotal: 100, paidAmount: 100, paymentStatus: 'PAID',
      items: const [{'name': 'Soap', 'quantity': 1, 'rate': 100}]);

  testWidgets('made: the client stays and is on the invoice', (t) async {
    answers.add(_made);
    await show(t, walkIn('SAL-1'));
    await issue(t);
    expect(asked.single, startsWith('CLI'));
    expect(listed().single['id'], asked.single);
    await close(t);
  });

  testWidgets('refused: the sentence is shown and the client is not left behind', (t) async {
    answers.add(_voided);
    await show(t, walkIn('SAL-2'));
    await issue(t);
    expect(find.textContaining('This bill was voided, so a GST invoice cannot be made for it.'), findsOneWidget);
    expect(clients, hasLength(1));
    expect(listed(), isEmpty);
    await close(t);
  });

  testWidgets('no answer: the client stays, and the next try uses them again', (t) async {
    answers.addAll([http.ClientException('Connection closed before full header was received'),
      {..._made, 'already_existed': true}]);
    await show(t, walkIn('SAL-3'));
    await issue(t);
    expect(find.textContaining('May have gone through'), findsOneWidget);
    expect(listed(), hasLength(1));
    await issue(t);
    expect(asked[1], asked[0]);
    expect(listed(), hasLength(1));
    await close(t);
  });

  testWidgets('the bill had its invoice already: the client was not used, so not left behind', (t) async {
    answers.add({..._made, 'already_existed': true});
    await show(t, walkIn('SAL-4'));
    await issue(t);
    expect(clients, hasLength(1));
    expect(listed(), isEmpty);
    await close(t);
  });

  testWidgets("the bill's own client is never taken out", (t) async {
    clients['C1'] = {'id': 'C1'};
    answers.add(_voided);
    await show(t, walkIn('SAL-5', clientId: 'C1'));
    await issue(t);
    expect(asked, ['C1']);
    expect(listed(), hasLength(1));
    await close(t);
  });

  testWidgets('cannot be taken out: it says so, with the refusal still shown', (t) async {
    refuseDelete = true;
    answers.add(_voided);
    await show(t, walkIn('SAL-6'));
    await issue(t);
    expect(find.textContaining(RegExp('This bill was voided.*New Buyer was added to your clients')), findsOneWidget);
    await close(t);
  });

  testWidgets('no GST invoice is offered on a voided bill', (t) async {
    for (final (json, offered) in [
      (<String, dynamic>{}, true),
      ({'status': 'REFUNDED'}, true),
      ({'voided_at': '2026-12-23T07:00:00Z'}, false),
      ({'status': 'VOIDED'}, false),
      ({'paymentStatus': 'VOIDED'}, false),
    ]) {
      await show(t, Invoice.fromSale(Sale.fromJson({
        'id': 'SAL-7', 'totalAmount': 100, 'paidAmount': 100, 'paymentStatus': 'PAID', ...json,
      })));
      expect(find.text(_offer), offered ? findsOneWidget : findsNothing, reason: '$json');
      await close(t);
    }
    // one that has its invoice still says so
    await show(t, Invoice.fromSale(Sale.fromJson({
      'id': 'SAL-8', 'totalAmount': 100, 'paymentStatus': 'VOIDED', 'invoice_id': 'INV-X',
    })));
    expect(find.textContaining('Issued · INV-X'), findsOneWidget);
    await close(t);
  });
}
