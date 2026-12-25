// "Issue GST invoice" for a walk-in bill. The server adds the client with the
// invoice (20270284); one without it needs them added first. Either way one bill
// never adds two, and the phone never takes one out. The real screen, on a
// played server.
import 'dart:async';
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
bool oldServer = false; // before 20270284
bool voided = false;
Map<String, dynamic>? issued; // the bill's GST invoice
final lose = <String?>[]; // per convert call: 'before' or 'after' it was made
int loseAdd = 0;
bool addArrives = true; // a lost add: did the server get it
bool readFails = false;
Completer<void>? readWaits; // a read that does not answer yet
final asked = <String?>[]; // the client each call named

http.Response _json(Object? b, http.Request r, [int s = 200]) => http.Response(jsonEncode(b), s,
    request: r, headers: {'content-type': 'application/json'});

http.ClientException _lost() => http.ClientException('Connection closed before full header was received');

Future<http.Response> _server(http.Request r) async {
  final table = r.url.path.split('/').last;
  if (table == 'convert_sale_to_invoice') {
    final c = (jsonDecode(r.body) as Map)['p_client_id'] as String?;
    asked.add(c);
    final lost = lose.isEmpty ? null : lose.removeAt(0);
    if (lost == 'before') throw _lost();
    if (voided) return _json({'code': '22023', 'hint': 'BILL_IS_VOIDED', 'message': _voided}, r, 400);
    if (issued != null) return _json({'invoice_number': 'INV/2026-27/0001', 'already_existed': true}, r);
    if (c != null && !clients.containsKey(c)) {
      if (oldServer) {
        return _json({
          'code': '23503',
          'message': 'insert or update on table "invoices" violates foreign key constraint "invoices_client_id_fkey"',
        }, r, 409);
      }
      clients[c] = {'id': c};
    }
    issued = {'client_id': c};
    if (lost == 'after') throw _lost();
    return _json({'invoice_number': 'INV/2026-27/0001', 'already_existed': false}, r);
  }
  if (table == 'clients' && r.method == 'POST') {
    final row = Map<String, dynamic>.from(jsonDecode(r.body) as Map);
    if (clients.containsKey(row['id'])) {
      return _json({'code': '23505', 'message': 'duplicate key value violates unique constraint "shops_pkey"'}, r, 409);
    }
    if (loseAdd == 0 || addArrives) clients[row['id'] as String] = row;
    if (loseAdd > 0) {
      loseAdd--;
      throw _lost();
    }
    return http.Response('', 201, request: r);
  }
  if (table == 'clients' && r.method != 'GET') fail('the phone changed a client');
  if (table == 'clients') {
    if (readWaits != null) await readWaits!.future;
    if (readFails) throw _lost();
    final id = r.url.queryParameters['id']?.substring(3);
    return _json([if (clients[id] != null) {'deleted_at': clients[id]!['deleted_at']}], r);
  }
  return _json(<Object>[], r);
}

const _voided = 'This bill was voided, so a GST invoice cannot be made for it.';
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
    lose.clear();
    oldServer = voided = false;
    issued = null;
    loseAdd = 0;
    addArrives = true;
    readFails = false;
    readWaits = null;
    asked.clear();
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

  var n = 0;
  String bill() => 'SAL-${++n}';
  final unclear = find.textContaining('May have gone through');

  for (final old in [false, true]) {
    group(old ? 'a server without 20270284:' : 'a server with 20270284:', () {
      setUp(() => oldServer = old);

      testWidgets('made: one client, on the invoice', (t) async {
        await show(t, walkIn(bill()));
        await issue(t);
        expect(issued!['client_id'], startsWith('CLI'));
        expect(listed().single['id'], issued!['client_id']);
        await close(t);
      });

      testWidgets('refused: the sentence is shown and nobody is added', (t) async {
        voided = true;
        await show(t, walkIn(bill()));
        await issue(t);
        expect(find.textContaining(_voided), findsOneWidget);
        expect(find.textContaining('was added to your clients'), findsNothing);
        expect(clients, isEmpty);
        await close(t);
      });

      testWidgets('the bill had its invoice already: nobody is added', (t) async {
        issued = {'client_id': null};
        await show(t, walkIn(bill()));
        await issue(t);
        expect(clients, isEmpty);
        await close(t);
      });

      testWidgets('the answer is lost, before or after it was made: the next try is the same client', (t) async {
        lose.addAll(old ? ['before', null, 'after'] : ['before', 'after']);
        await show(t, walkIn(bill()));
        await issue(t);
        expect(unclear, findsOneWidget);
        await issue(t);
        await issue(t);
        expect(asked.toSet(), hasLength(1));
        expect(listed().single['id'], issued!['client_id']);
        await close(t);
      });

      testWidgets("the bill's own client goes as they are", (t) async {
        clients['C1'] = {'id': 'C1'};
        voided = true;
        await show(t, walkIn(bill(), clientId: 'C1'));
        await issue(t);
        expect(asked, ['C1']);
        expect(listed(), hasLength(1));
        await close(t);
      });
    });
  }

  group('a server without 20270284:', () {
    setUp(() => oldServer = true);

    testWidgets('the answer to adding the client is lost: still one client', (t) async {
      loseAdd = 3;
      lose.addAll([null, 'before']);
      await show(t, walkIn(bill()));
      await issue(t);
      await issue(t);
      expect(listed().single['id'], issued!['client_id']);
      await close(t);
    });

    testWidgets('added, no answer, then refused: the client stays and the screen says so', (t) async {
      lose.addAll([null, 'before']);
      await show(t, walkIn(bill()));
      await issue(t);
      expect(find.textContaining('was added to your clients'), findsNothing);
      voided = true;
      await t.pump(const Duration(seconds: 10)); // the first message goes
      await pumps(t);
      await issue(t);
      expect(listed(), hasLength(1));
      expect(find.textContaining(RegExp('This bill was voided.*New Buyer was added to your clients')), findsOneWidget);
      await close(t);
    });

    for (final (name, arrives, unread, says) in [
      ('the client arrived: says that they were added', true, false, 'New Buyer was added to your clients'),
      ('nobody arrived: says nothing about them', false, false, null),
      ('and they cannot be read: says that it could not be confirmed', false, true, 'could not be confirmed whether New Buyer was added'),
    ]) {
      testWidgets('adding got no answer, then refused; $name', (t) async {
        loseAdd = 1;
        addArrives = arrives;
        lose.addAll([null, 'before']);
        await show(t, walkIn(bill()));
        await issue(t);
        voided = true;
        readFails = unread;
        await t.pump(const Duration(seconds: 10)); // the first message goes
        await pumps(t);
        await issue(t);
        expect(find.textContaining(_voided), findsOneWidget);
        // what became of the client: with the refusal, or after it
        final said = <String>{};
        void read() => said.addAll(find.textContaining('to your clients').evaluate().map((e) => (e.widget as Text).data ?? ''));
        read();
        await t.pump(const Duration(seconds: 10));
        await pumps(t);
        read();
        expect(listed(), hasLength(arrives ? 1 : 0));
        expect(said, says == null ? isEmpty : hasLength(1));
        if (says != null) expect(said.single, contains(says));
        await close(t);
      });
    }

    group('a client read that does not answer:', () {
      Future<void> twice(WidgetTester t) async {
        readWaits = Completer<void>();
        loseAdd = 1;
        lose.addAll([null, 'before']);
        await show(t, walkIn(bill()));
        await issue(t);
        voided = true;
        await t.pump(const Duration(seconds: 10)); // the first message goes
        await pumps(t);
        await issue(t);
        await t.pump(const Duration(milliseconds: 1500)); // 3 seconds at most in all
        await pumps(t);
        expect(find.textContaining(_voided), findsOneWidget);
      }

      testWidgets('the refusal does not wait for it; what became of the client comes after', (t) async {
        await twice(t);
        expect(find.textContaining('to your clients'), findsNothing);
        readWaits!.complete();
        await t.pump(const Duration(seconds: 10));
        await pumps(t);
        expect(find.textContaining('New Buyer was added to your clients'), findsOneWidget);
        await close(t);
      });

      testWidgets('the read answers and the next try is made while the refusal still shows: only the success is said', (t) async {
        await twice(t);
        readWaits!.complete();
        await pumps(t); // the late message waits behind the refusal
        expect(find.textContaining(_voided), findsOneWidget);
        voided = false; // put back
        await issue(t);
        expect(issued, isNotNull);
        final said = <String>[];
        for (var i = 0; i < 40; i++) {
          await t.pump(const Duration(milliseconds: 500));
          said.addAll(find.descendant(of: find.byType(SnackBar), matching: find.byType(Text)).evaluate().map((e) => (e.widget as Text).data ?? ''));
        }
        expect(said.join(), contains('GST Invoice INV/2026-27/0001 created'));
        expect(said.join(), isNot(contains('to your clients')));
        await close(t);
      });

      testWidgets('the next try made the invoice first: nothing is said about them', (t) async {
        await twice(t);
        voided = false; // put back
        await t.pump(const Duration(seconds: 10));
        await pumps(t);
        await issue(t);
        await t.pump(const Duration(milliseconds: 1500));
        await pumps(t);
        expect(issued, isNotNull);
        readWaits!.complete();
        await t.pump(const Duration(seconds: 10));
        await pumps(t);
        expect(find.textContaining('to your clients'), findsNothing);
        await close(t);
      });
    });

    testWidgets('the person deleted that client meanwhile: the next try does not name them', (t) async {
      lose.addAll([null, 'before']);
      await show(t, walkIn(bill()));
      await issue(t);
      final first = listed().single..['deleted_at'] = '2026-12-24T10:00:00Z';
      await issue(t);
      expect(issued!['client_id'], isNot(first['id']));
      expect(listed().single['id'], issued!['client_id']);
      await close(t);
    });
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
