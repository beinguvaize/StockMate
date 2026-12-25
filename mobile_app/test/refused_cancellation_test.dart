// A cancellation (void_sale) that waited on the phone and was then refused:
// both lists name the bill, give the reason in plain words, and Discard says
// what it does: the cancellation goes, the bill stays.

import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart';
import 'package:mobile_app/core/database/offline_sales_ui.dart';
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/features/settings/presentation/sync_diagnostics_screen.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;

import 'support/fake_sync_transport.dart';

const _refund = 'Money was paid back on a return of this bill. '
    'Delete that refund first, then void the bill.';

void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  late AppDatabase db;
  late FakeSyncTransport net;
  late SyncService svc;

  setUp(() {
    db = AppDatabase.connect(NativeDatabase.memory());
    net = FakeSyncTransport(online: false);
    svc = SyncService(db, transport: net, autoStart: false);
  });
  tearDown(() => svc.dispose());

  Future<void> settle(WidgetTester t) async {
    for (var i = 0; i < 10; i++) {
      await t.pump(const Duration(milliseconds: 50));
    }
  }

  // Queued inside the test: the database answers on the tester's clock.
  Future<void> pump(WidgetTester t, Widget home) async {
    await svc.rpcOnlineOrQueue('void_sale',
        {'p_id': 'SAL-7', 'p_reason': 'UPI payment not received', 'p_user_id': 'u1'});
    net.online = true;
    net.refuse['SAL-7'] = _refund;
    await svc.sync();
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1.0;
    addTearDown(t.view.reset);
    await t.pumpWidget(ProviderScope(
      overrides: [
        databaseProvider.overrideWithValue(db),
        syncServiceProvider.overrideWithValue(svc),
        tenantContextProvider.overrideWith((ref) async => null),
      ],
      child: MaterialApp(home: home),
    ));
    await settle(t);
  }

  Future<void> discardAndCheck(WidgetTester t) async {
    await t.tap(find.text('Discard'));
    await settle(t);
    expect(find.text('Discard this cancellation?'), findsOneWidget);
    expect(find.textContaining('Bill SAL-7 stays in your books and is NOT cancelled'),
        findsOneWidget);
    expect(find.textContaining('will not appear in your books'), findsNothing);
    expect(find.textContaining('will NOT be recorded'), findsNothing);
    await t.tap(find.text('Discard').last);
    await settle(t);
    final rows = await db.select(db.syncMutations).get();
    expect(rows.single.status, JobStatus.discarded);
    await t.pumpWidget(const SizedBox());
    await t.pump(const Duration(seconds: 1));
  }

  testWidgets('the sheet behind the red line names the bill', (t) async {
    await pump(t, const Scaffold(body: OfflineSalesBanner()));
    await t.tap(find.byKey(const Key('offline-sales-banner')));
    await settle(t);
    expect(find.text('Cancellation of bill SAL-7'), findsOneWidget);
    expect(find.text('Refused by the server · bill not cancelled'), findsOneWidget);
    expect(find.text(_refund), findsOneWidget);
    expect(find.textContaining('other change'), findsNothing);
    expect(find.textContaining('₹'), findsNothing, reason: 'no amount is known here');
    await discardAndCheck(t);
  });

  testWidgets('Sync diagnostics names it too, without the server\'s raw words', (t) async {
    await pump(t, const SyncDiagnosticsScreen());
    expect(find.text('Cancellation of bill SAL-7'), findsOneWidget);
    expect(find.text('Sale'), findsNothing);
    expect(find.textContaining('void_sale'), findsNothing);
    expect(find.textContaining('PostgrestException'), findsNothing);
    expect(find.textContaining(_refund), findsOneWidget);
    await discardAndCheck(t);
  });

  test('plain reasons', () {
    RefusalInfo of(String msg, String code) => describeRefusal(
        'PostgrestException(message: $msg, code: $code, details: , hint: null)',
        rpcName: 'void_sale');
    expect(of('Access denied', 'P0001').title, 'Not allowed');
    expect(of('Sale SAL-7 not found', 'P0001').title, 'Bill not found');
    expect(of('DAY_CLOSED: That day is closed.', 'P0001').reason, 'That day is closed.');
    final raw = of('duplicate key value violates unique constraint "x"', '23505');
    expect(raw.reason, 'The server could not cancel it.');
    expect(raw.whatToDo, contains('not cancelled'));
    expect(describeRefusal(SyncService.kUnconfirmed, rpcName: 'void_sale').title,
        'May already be cancelled');
  });
}
