// Discard asks the server first. The dangerous cases: the server has the bill
// (its answer was lost), no answer, a lost sign-in, another shop's job, a
// payment of its own, tried again meanwhile. Real outbox, stand-in server.

import 'dart:async';
import 'dart:convert' show jsonEncode;

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/offline_sales_ui.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/print/web_print_service.dart' show appNavigatorKey;
import 'package:mobile_app/core/sync/discard_check.dart';
import 'package:mobile_app/core/sync/discard_dialogs.dart';
import 'package:mobile_app/features/settings/presentation/sync_diagnostics_screen.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

import 'support/fake_server_look.dart';
import 'support/fake_sync_transport.dart';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late AppDatabase db;
  late FakeSyncTransport net;
  late FakeServerLook look;
  late AskingSyncService svc;
  late List<DiscardOutcome> said;

  setUp(() {
    db = AppDatabase.connect(NativeDatabase.memory());
    net = FakeSyncTransport(online: true);
    look = FakeServerLook();
    said = [];
    svc = AskingSyncService(db, look: look, transport: net, autoStart: false, onOutcome: said.add);
  });
  tearDown(() => svc.dispose());

  Future<int> job(String rpc, Map<String, dynamic> payload,
          {String status = JobStatus.failed, String error = 'NEGATIVE_STOCK_BLOCKED: Salt has 0 in stock'}) =>
      db.into(db.syncMutations).insert(SyncMutationsCompanion.insert(
          targetTable: 'rpc:$rpc', action: 'rpc', payload: _json(payload), rpcName: Value(rpc),
          status: Value(status), attempts: const Value(1), lastError: Value(status == JobStatus.failed ? error : null)));
  Future<int> bill(String id, {String shop = 'T1', String status = JobStatus.failed}) =>
      job('process_sale', {...saleParams(id, total: 340), 'p_tenant_id': shop}, status: status);
  Future<int> pay(String id, List<String> bills, {String status = JobStatus.pending}) => job('settle_client_payment',
      {'p_id': id, 'p_tenant_id': 'T1', 'p_client_id': 'C1', 'p_amount': 100, 'p_bills': bills}, status: status);
  Future<Map<String, String>> states() async => {
        for (final j in await db.select(db.syncMutations).get()) jobPayload(j)['p_id'].toString(): j.status
      };

  group('the server', () {
    test('does not have it: it goes, with its own payment; the others stay', () async {
      final id = await bill('B1');
      await bill('B2');
      await pay('CP1', ['B1']);
      await pay('CP2', ['INV-B1'], status: JobStatus.failed);
      await pay('CP3', ['B1', 'B2']);
      await svc.discardJob(id);
      expect(said.single.kind, DiscardKind.discarded);
      expect(await states(), {
        'B1': 'DISCARDED', 'B2': 'FAILED', 'CP1': 'DISCARDED', 'CP2': 'DISCARDED', 'CP3': 'PENDING',
      });
      expect(look.asked, containsAll(['sales B1', 'client_payments CP1', 'client_payments CP2']));
    });

    test('has it: nothing is discarded, the job is done and its payment is sent', () async {
      look.tables['sales']!.add({'id': 'B1', 'tenant_id': 'T1', 'totalAmount': 340});
      final id = await bill('B1');
      await pay('CP1', ['B1'], status: JobStatus.failed);
      await svc.discardJob(id);
      expect(said.single.kind, DiscardKind.saved);
      expect(said.single.amount, 340);
      expect(await states(), {'B1': 'SUCCESS', 'CP1': 'SUCCESS'});
      expect(net.calls, ['settle_client_payment:CP1'], reason: 'the bill itself is not sent again');
    });

    test('has its payment but not the bill: nothing is touched', () async {
      look.tables['client_payments']!.add({'id': 'CP1', 'tenant_id': 'T1'});
      final id = await bill('B1');
      await pay('CP1', ['B1']);
      await svc.discardJob(id);
      expect(said.single.kind, DiscardKind.kept);
      expect(await states(), {'B1': 'FAILED', 'CP1': 'PENDING'});
    });
  });

  group('not sure: nothing is discarded, and it says why', () {
    Future<void> kept(int id, String why) async {
      final before = await states();
      await svc.discardJob(id);
      expect(said.single.kind, DiscardKind.kept);
      expect(said.single.why, contains(why));
      expect(await states(), before);
    }

    test('no internet: the server is not even asked', () async {
      net.online = false;
      await kept(await bill('B1'), 'no internet');
      expect(look.asked, isEmpty);
    });
    test('no answer', () async {
      look.fail = TimeoutException('slow');
      await kept(await bill('B1'), 'did not answer');
    });
    test('a refused read', () async {
      look.fail = PostgrestException(message: 'permission denied for table sales', code: '42501');
      await kept(await bill('B1'), 'permission denied');
    });
    test('signed out: every read is empty', () async {
      look.signedInTo = null;
      await kept(await bill('B1'), 'sign-in');
    });
    test('the sign-in is lost during the read', () async {
      look.onRow = () async => look.signedInTo = null;
      await kept(await bill('B1'), 'does not know this sign-in');
    });
    test("another shop's bill", () async => kept(await bill('B1', shop: 'T2'), 'another shop'));
    test('the rights hide the bills', () async {
      look.tables['sales']!.clear();
      await kept(await bill('B1'), 'shows no bills');
    });
    test('a waiting bill', () async => kept(await bill('B1', status: JobStatus.pending), 'not refused any more'));
    test('tried again while the server was asked', () async {
      final id = await bill('B1');
      look.onRow = () => (db.update(db.syncMutations)..where((t) => t.id.equals(id)))
          .write(const SyncMutationsCompanion(attempts: Value(2)));
      await kept(id, 'tried again meanwhile');
    });
  });

  group('on the screen', () {
    Future<void> settle(WidgetTester t) async {
      for (var i = 0; i < 12; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
    }

    Future<void> open(WidgetTester t, Widget child) async {
      svc.dispose();
      svc = AskingSyncService(db, look: look, transport: net, autoStart: false,
          onOutcome: (o) => unawaited(showDiscardOutcome(appNavigatorKey.currentContext, o)));
      t.view.physicalSize = const Size(390, 1400);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          syncServiceProvider.overrideWithValue(svc),
          tenantContextProvider.overrideWith((ref) async => null),
        ],
        child: MaterialApp(navigatorKey: appNavigatorKey, home: Scaffold(body: child)),
      ));
      await settle(t);
    }

    Future<void> close(WidgetTester t) async {
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 1));
    }

    testWidgets('Sync Diagnostics: discarded, and then listed with its reason', (t) async {
      await job('process_sale', {...saleParams('B1', total: 340), 'p_tenant_id': null});
      await open(t, const SyncDiagnosticsScreen());
      await t.tap(find.text('Discard'));
      await settle(t);
      expect(find.text('Discard bill B1?'), findsOneWidget);
      expect(find.textContaining('We check with the server first.'), findsOneWidget);
      await t.tap(find.text('Discard').last);
      await settle(t);
      expect(find.text('DISCARDED ON THIS PHONE'), findsOneWidget);
      expect(find.text('Bill B1'), findsOneWidget);
      expect(find.text('Was refused: not enough stock'), findsOneWidget);
      expect(find.text('Retry'), findsNothing);
      await close(t);
    });

    testWidgets('Sync Diagnostics without internet: Discard is off', (t) async {
      net.online = false;
      await bill('B1');
      await open(t, const SyncDiagnosticsScreen());
      expect(find.textContaining('No internet. Discard is off.'), findsOneWidget);
      await t.tap(find.text('Discard'));
      await settle(t);
      expect(find.text('Discard bill B1?'), findsNothing);
      await close(t);
    });

    testWidgets('Sales on this phone follows the same rule: saved already, so it says so', (t) async {
      look.tables['sales']!.add({'id': 'B1', 'tenant_id': 'T1', 'totalAmount': 340});
      await bill('B1');
      await open(t, const OfflineSalesBanner());
      await t.tap(find.byKey(const Key('offline-sales-banner')));
      await settle(t);
      await t.tap(find.text('Discard'));
      await settle(t);
      await t.tap(find.byKey(const Key('confirm-discard')));
      await settle(t);
      expect(find.text('Nothing was discarded'), findsOneWidget);
      expect(find.textContaining('Bill B1 is already saved. The server has it, for ₹340.00.'), findsOneWidget);
      expect(await states(), {'B1': 'SUCCESS'});
      await close(t);
    });
  });
}

String _json(Map<String, dynamic> m) => jsonEncode(m);
