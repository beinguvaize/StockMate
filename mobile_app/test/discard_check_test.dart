// Discard asks the server first. The dangerous cases: the server has the bill
// (its answer was lost), no answer, a lost sign-in, another shop's job, a
// payment of its own, tried again meanwhile. Real outbox, stand-in server.

import 'dart:async';
import 'dart:convert' show jsonEncode;
import 'dart:io';

import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' hide Tenant;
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
      for (var i = 0; i < 100 && (await states())['CP1'] != 'SUCCESS'; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await states(), {'B1': 'SUCCESS', 'CP1': 'SUCCESS'});
      expect(net.calls, ['settle_client_payment:CP1'], reason: 'the bill itself is not sent again');
    });

    test('has it, and the others take long to send: the answer does not wait for them', () async {
      look.tables['sales']!.add({'id': 'B1', 'tenant_id': 'T1', 'totalAmount': 340});
      final id = await bill('B1');
      final slow = _SlowSync(db, look: look, transport: net, autoStart: false, onOutcome: said.add);
      addTearDown(slow.dispose);
      await slow.discardJob(id).timeout(const Duration(seconds: 2));
      expect(said.single.kind, DiscardKind.saved);
      expect(slow.sending, isTrue);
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

  group('pressed twice', () {
    test('on a slow net: the second press joins the first, one answer is told', () async {
      final gate = Completer<void>();
      look.onRow = () => gate.future;
      final id = await bill('B1');
      final both = [svc.discardJob(id), svc.discardJob(id)];
      await Future<void>.delayed(const Duration(milliseconds: 20));
      gate.complete();
      await Future.wait(both);
      expect(said.map((o) => o.kind), [DiscardKind.discarded]);
      expect(look.asked.where((a) => a == 'sales B1'), hasLength(1));
      expect(await states(), {'B1': 'DISCARDED'});
    });

    test('once more on one that is saved: "already saved" again', () async {
      look.tables['sales']!.add({'id': 'B1', 'tenant_id': 'T1', 'totalAmount': 340});
      final id = await bill('B1');
      await svc.discardJob(id);
      await svc.discardJob(id);
      expect(said.map((o) => o.kind), [DiscardKind.saved, DiscardKind.saved]);
      expect(discardWords(said.last)!.message, startsWith('Bill B1 is already saved.'));
    });

    test('once more after it is gone: still "discarded"', () async {
      final id = await bill('B1');
      await svc.discardJob(id);
      await svc.discardJob(id);
      expect(said.map((o) => o.kind), [DiscardKind.discarded, DiscardKind.discarded]);
    });

    test('discarded by another window while the server was asked', () async {
      final id = await bill('B1');
      look.onRow = () => (db.update(db.syncMutations)..where((t) => t.id.equals(id)))
          .write(const SyncMutationsCompanion(status: Value('DISCARDED')));
      await svc.discardJob(id);
      expect(said.single.kind, DiscardKind.discarded);
    });
  });

  group('other refused entries', () {
    Future<String> after(String table, String action, Map<String, dynamic> p, {String? rpc}) async {
      final id = await db.into(db.syncMutations).insert(SyncMutationsCompanion.insert(
          targetTable: table, action: action, payload: _json(p), rpcName: Value(rpc),
          status: const Value('FAILED'), attempts: const Value(1), lastError: const Value('boom')));
      await svc.discardJob(id);
      return (await (db.select(db.syncMutations)..where((t) => t.id.equals(id))).getSingle()).status;
    }

    Map<String, dynamic> expense(String id) => {'id': id, 'tenant_id': 'T1', 'amount': 500, 'payment_method': 'CASH'};

    for (final (name, table, action, p, rpc) in <(String, String, String, Map<String, dynamic>, String?)>[
      ('a cancelling', 'rpc:void_sale', 'rpc', {'p_id': 'X9'}, 'void_sale'),
      ('a change of a bill', 'sales', 'update', {'id': 'X9', 'fields': <String, dynamic>{}}, null),
      ('a bill without a shop', 'rpc:process_sale', 'rpc', {'p_id': 'X9'}, 'process_sale'),
    ]) {
      test('$name of another shop, which it does not name: kept', () async {
        look.tables['sales']!.add({'id': 'X9', 'tenant_id': 'T2'});
        expect(await after(table, action, p, rpc: rpc), 'FAILED');
        expect(said.single.why, contains('If you have another shop, sign in there. If not, share the export with support'));
      });
    }
    test('nothing known of it: it says what the server does not have', () async {
      await after('products', 'update', {'id': 'GONE', 'fields': <String, dynamic>{}});
      expect(said.single.why, startsWith('the server does not have this product.'));
      await after('rpc:void_sale', 'rpc', {'p_id': 'GONE'}, rpc: 'void_sale');
      expect(said.last.why, startsWith('the server does not have this bill.'));
    });
    test('its bill was discarded on this phone: a later change and a cancelling go too', () async {
      await svc.discardJob(await bill('B1'));
      expect(await after('sales', 'update', {'id': 'B1', 'fields': <String, dynamic>{}}), 'DISCARDED');
      expect(await after('rpc:void_sale', 'rpc', {'p_id': 'B1'}, rpc: 'void_sale'), 'DISCARDED');
    });
    test('its bill was made on this phone in another shop: kept, and it says so', () async {
      await bill('B7', shop: 'T2', status: 'DISCARDED');
      expect(await after('sales', 'update', {'id': 'B7', 'fields': <String, dynamic>{}}), 'FAILED');
      expect(said.single.why, contains('another shop than the one signed in'));
    });
    test('a refused new product takes its changes along, the others stay', () async {
      Future<void> put(String table, String action, Map<String, dynamic> p, {String? rpc, String status = 'FAILED'}) =>
          db.into(db.syncMutations).insert(SyncMutationsCompanion.insert(
              targetTable: table, action: action, payload: _json(p), rpcName: Value(rpc), status: Value(status)));
      await put('products', 'update', {'id': 'NEW', 'fields': {'name': 'y'}});
      await put('rpc:adjust_inventory_atomic', 'rpc', {'p_product_id': 'NEW', 'p_tenant_id': 'T1', 'p_amount': 5},
          rpc: 'adjust_inventory_atomic', status: 'PENDING');
      await put('products', 'update', {'id': 'OLD', 'fields': {'name': 'z'}});
      await db.into(db.products).insert(ProductsCompanion.insert(id: 'NEW', tenantId: 'T1', name: 'y'));
      expect(await after('products', 'upsert', {'id': 'NEW', 'tenant_id': 'T1', 'name': 'x'}), 'DISCARDED');
      expect([for (final j in await db.select(db.syncMutations).get()) j.status],
          ['DISCARDED', 'DISCARDED', 'FAILED', 'DISCARDED']);
      expect(await db.select(db.products).get(), isEmpty);
      // One made after that.
      expect(await after('products', 'update', {'id': 'NEW', 'fields': <String, dynamic>{}}), 'DISCARDED');
    });
    test('a new product the server has: nothing is discarded', () async {
      look.tables['products']!.add({'id': 'NEW', 'tenant_id': 'T1'});
      expect(await after('products', 'upsert', {'id': 'NEW', 'tenant_id': 'T1', 'name': 'x'}), 'SUCCESS');
      expect(discardWords(said.single)!.message, contains('This product is already saved. The server has it. It is in your list.'));
    });

    test('a change of a bill of this shop goes', () async {
      expect(await after('sales', 'update', {'id': 'OLD', 'fields': <String, dynamic>{}}), 'DISCARDED');
    });

    test('an expense the server has: nothing is discarded', () async {
      look.tables['expenses']!.add({'id': 'E1', 'tenant_id': 'T1', 'amount': 500});
      expect(await after('expenses', 'upsert', expense('E1')), 'SUCCESS');
      expect(discardWords(said.single)!.message, contains('This expense is already saved. The server has it, for ₹500.00.'));
    });
    test('an expense the server does not have goes', () async {
      expect(await after('expenses', 'upsert', expense('E1')), 'DISCARDED');
      expect(look.asked, contains('expenses E1'));
    });
    test('an expense, no answer: kept', () async {
      look.fail = TimeoutException('slow');
      expect(await after('expenses', 'upsert', expense('E1')), 'FAILED');
    });
    for (final (name, rpc, table, key, mark) in [
      ('cancelling a bill', 'void_sale', 'sales', 'p_id', 'voided_at'),
      ('removing a payment', 'delete_client_payment', 'client_payments', 'p_payment_id', 'deleted_at'),
    ]) {
      test('$name: done already, so it is not discarded', () async {
        look.tables[table]!.add({'id': 'X1', 'tenant_id': 'T1', mark: '2026-12-01'});
        expect(await after('rpc:$rpc', 'rpc', {key: 'X1'}, rpc: rpc), 'SUCCESS');
        expect(discardWords(said.single)!.message, contains('already'));
      });
      test('$name: not done, so it goes', () async {
        look.tables[table]!.add({'id': 'X1', 'tenant_id': 'T1'});
        expect(await after('rpc:$rpc', 'rpc', {key: 'X1'}, rpc: rpc), 'DISCARDED');
      });
    }
    test('a stock change cannot be asked about: the question says so', () async {
      await db.into(db.syncMutations).insert(SyncMutationsCompanion.insert(
          targetTable: 'rpc:adjust_inventory_atomic', action: 'rpc', payload: _json({'p_product_id': 'P1', 'p_amount': 5}),
          rpcName: const Value('adjust_inventory_atomic'), status: const Value('FAILED')));
      final words = discardQuestion((await db.select(db.syncMutations).get()).single).message;
      expect(words, contains('We cannot check this one with the server'));
      expect(words, isNot(contains('₹')));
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
      await kept(await bill('B1'), 'Save another bill, then discard this one');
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

    Future<void> open(WidgetTester t, Widget child,
        {Size size = const Size(390, 1400), double scale = 1, Future<TenantContext?> Function()? shop}) async {
      svc.dispose();
      svc = AskingSyncService(db, look: look, transport: net, autoStart: false,
          onAsking: (end) => unawaited(showDiscardAsking(appNavigatorKey.currentContext, end)),
          onOutcome: (o) => unawaited(showDiscardOutcome(appNavigatorKey.currentContext, o)));
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      await t.pumpWidget(ProviderScope(
        overrides: [
          databaseProvider.overrideWithValue(db),
          syncServiceProvider.overrideWithValue(svc),
          tenantContextProvider.overrideWith((ref) async => shop == null ? _shop : await shop()),
        ],
        child: MaterialApp(
            builder: (c, w) => MediaQuery(
                data: MediaQuery.of(c).copyWith(textScaler: TextScaler.linear(scale)), child: w!),
            navigatorKey: appNavigatorKey, home: Scaffold(body: child)),
      ));
      await settle(t);
    }

    Future<void> close(WidgetTester t) async {
      await t.pumpWidget(const SizedBox());
      await t.pump(const Duration(seconds: 1));
    }

    testWidgets('Sync Diagnostics: discarded, and then listed with its reason', (t) async {
      await job('process_sale', {...saleParams('B1', total: 340), 'p_tenant_id': 'T1'});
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

    for (final (name, screen) in [('Sales on this phone', false), ('Sync Diagnostics', true)]) {
      testWidgets('$name, slow net: it says it is asking, and nothing behind it can be pressed', (t) async {
        final gate = Completer<void>();
        look.onRow = () => gate.future;
        await job('process_sale', {...saleParams('B1', total: 340), 'p_tenant_id': 'T1'});
        await open(t, screen ? const SyncDiagnosticsScreen() : const OfflineSalesBanner());
        if (!screen) {
          await t.tap(find.byKey(const Key('offline-sales-banner')));
          await settle(t);
        }
        await t.tap(find.text('Discard'));
        await settle(t);
        await t.tap(find.text('Discard').last);
        await settle(t);
        expect(find.text('Asking the server…'), findsOneWidget);
        expect(find.text('Discard').hitTestable(), findsNothing);
        expect(find.text('Retry').hitTestable(), findsNothing);
        await t.binding.handlePopRoute();
        await settle(t);
        expect(find.text('Asking the server…'), findsOneWidget);
        gate.complete();
        await settle(t);
        expect(find.text('Asking the server…'), findsNothing);
        expect(find.text('Nothing was discarded'), findsNothing);
        expect(await states(), {'B1': 'DISCARDED'});
        await close(t);
      });
    }

    testWidgets('the discarded ones fill in when the shop is known later', (t) async {
      await svc.discardJob(await bill('B1'));
      final known = Completer<TenantContext?>();
      await open(t, const SyncDiagnosticsScreen(), shop: () => known.future);
      expect(find.text('Bill B1'), findsNothing);
      known.complete(_shop);
      await settle(t);
      expect(find.text('Bill B1'), findsOneWidget);
      await close(t);
    });

    // The sheet "Sales on this phone" asks with the same dialog (showBlDialog).
    testWidgets('320 wide, text twice as large: the last line is seen before Discard', (t) async {
      // Real letter shapes: the test ones are as wide as they are high.
      await t.runAsync(() async {
        final f = File('${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts/Roboto-Medium.ttf');
        for (final w in ['regular', '500', '600', '700']) {
          for (final family in ['Inter', 'InterTight']) {
            await (FontLoader('${family}_$w')..addFont(Future.value(ByteData.sublistView(f.readAsBytesSync())))).load();
          }
        }
      });
      const id = 'SAL-9F3C2B7A11D04E68';
      await job('process_sale', {...saleParams(id, total: 1234567.89), 'p_tenant_id': 'T1'});
      await open(t, const SyncDiagnosticsScreen(), size: const Size(320, 640), scale: 2);
      await t.scrollUntilVisible(find.text('Discard'), 100, scrollable: find.byType(Scrollable).first);
      await settle(t);
      await t.tap(find.text('Discard'));
      await settle(t);
      final press = find.text('Discard').last;
      expect(t.getTopLeft(press).dy, greaterThan(640), reason: 'below the words, not over them');
      await t.ensureVisible(press);
      await settle(t);
      expect(t.getBottomLeft(find.textContaining('nothing is discarded.')).dy, lessThan(t.getTopLeft(press).dy));
      await t.tap(press);
      await settle(t);
      expect(await states(), {id: 'DISCARDED'});
      await close(t);
    });
  });
}

const _shop = TenantContext(
    userProfile: UserProfile(id: 'U1', email: '', name: 'A', roles: ['OWNER'], tenantId: 'T1'),
    tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'ENTERPRISE', status: 'ACTIVE'));

/// Twenty waiting bills on a slow net: the send does not end.
class _SlowSync extends AskingSyncService {
  _SlowSync(super.db, {required super.look, super.transport, super.autoStart, super.onOutcome});
  bool sending = false;

  @override
  Future<void> sync({bool force = false}) {
    sending = true;
    return Completer<void>().future;
  }
}

String _json(Map<String, dynamic> m) => jsonEncode(m);
