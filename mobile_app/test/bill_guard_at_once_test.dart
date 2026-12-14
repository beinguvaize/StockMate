// Every action that needs a bill on the server (payment, IRN, GST
// conversion, UPI retry, print/share through the web layout, delete) waits
// for a bill queued at once ('rpc:process_sale', made offline) the same way a
// return does, not only for a waiting bill (send_bills_mode).
//
//   online:  the bill is sent first (queue order), then the action goes.
//   offline: the action is not sent; "This bill is still being saved. Try
//            again in a moment." shows. Print/share instead print from this
//            phone (its own layout), nothing refused.
//   batch mode (waiting bill): unchanged.

import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/sync/bill_guard.dart';
import 'package:mobile_app/core/sync/money_actions.dart';
import 'package:mobile_app/core/sync/sync_modes.dart';
import 'package:mobile_app/features/sales/presentation/bill_actions.dart';
import 'package:mobile_app/main.dart' show syncServiceProvider;

import 'support/fake_sync_transport.dart';

/// The server side of the delete sheet: answers the sale row only once the
/// bill has really reached [net].
class _Api extends Fake implements MoneyActionsApi {
  _Api(this.net);
  final FakeSyncTransport net;
  final reads = <String>[];
  @override
  Future<bool> isOnline() async => net.online;
  @override
  Future<Map<String, dynamic>?> saleRow(String t, String id) async {
    reads.add(id);
    return net.recorded.containsKey(id)
        ? {'id': id, 'totalAmount': 100, 'paymentMethod': 'CASH', 'paymentStatus': 'PAID', 'paidAmount': 100}
        : null;
  }

  @override
  Future<int> saleReturnCount(String t, String id) async => 0;
  @override
  Future<List<Map<String, dynamic>>> saleInvoices(String t, String id) async => [];
}

/// The delete sheet's sync service: the real ensureSaleOnServer is covered
/// above and in return_waits_for_bill_test; here it stands for its two
/// outcomes (drift does not run under the widget test's fake clock).
class _SheetSync extends Fake implements SyncService {
  _SheetSync(this.net);
  final FakeSyncTransport net;
  final asked = <String>[];
  @override
  Future<void> ensureSaleOnServer(String saleId, {Duration wait = SyncService.kBillSendWait}) async {
    asked.add(saleId);
    if (!net.online) throw const BillNotSentException(SyncService.kBillStillSaving);
    net.calls.add('process_sale:$saleId');
    net.recorded[saleId] = {'id': saleId};
  }
}

const _owner = TenantContext(
  userProfile: UserProfile(
      id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
  tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
);

void main() {
  late AppDatabase db;
  late FakeSyncTransport net;
  late SyncService svc;

  setUp(() {
    db = AppDatabase.connect(NativeDatabase.memory());
    net = FakeSyncTransport(online: false);
    svc = SyncService(db, transport: net, autoStart: false);
  });
  tearDown(() async {
    svc.dispose();
    await db.close();
  });

  /// Pumps a button that runs [go] and keeps its answer in [out].
  Future<void> pump(WidgetTester t, Future<Object?> Function(BuildContext) go,
      List<Object?> out) async {
    await t.pumpWidget(ProviderScope(
      overrides: [syncServiceProvider.overrideWithValue(svc)],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) => TextButton(
                onPressed: () async => out.add(await go(c)), child: const Text('go')),
          ),
        ),
      ),
    ));
  }

  Future<void> press(WidgetTester t) async {
    await t.runAsync(() async {
      await t.tap(find.text('go'));
      // Let the real database and queue finish.
      for (var i = 0; i < 20; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    await t.pump();
  }

  group('payment, IRN, GST conversion, UPI retry (ensureBillOnServer)', () {
    testWidgets('queued at once, online: the bill is sent first, then the action',
        (t) async {
      await t.runAsync(() async {
        await svc.sendSale(saleParams('SAL-0'));
        await svc.sendSale(saleParams('SAL-A'));
      });
      net.online = true;
      final out = <Object?>[];
      await pump(t, (c) => ensureBillOnServer(c, 'SAL-A'), out);
      await press(t);
      expect(out, [true]);
      expect(net.calls, ['process_sale:SAL-0', 'process_sale:SAL-A']);
      expect(find.byKey(const Key('bill-not-sent')), findsNothing);
    });

    testWidgets('queued at once, offline: not let through, the sentence shows',
        (t) async {
      await t.runAsync(() => svc.sendSale(saleParams('SAL-A')));
      final out = <Object?>[];
      await pump(t, (c) => ensureBillOnServer(c, 'SAL-A'), out);
      await press(t);
      expect(out, [false]);
      expect(net.calls, isEmpty);
      expect(find.text('This bill is still being saved. Try again in a moment.'),
          findsOneWidget);
    });

    testWidgets('refused by the server: says so, in its words', (t) async {
      await t.runAsync(() => svc.sendSale(saleParams('SAL-A')));
      net.online = true;
      net.refuse['SAL-A'] = 'Not enough stock for Salt';
      final out = <Object?>[];
      await pump(t, (c) => ensureBillOnServer(c, 'SAL-A'), out);
      await press(t);
      expect(out, [false]);
      expect(find.textContaining('The server refused bill SAL-A'), findsOneWidget);
      expect(find.textContaining('still being saved'), findsNothing);
    });

    testWidgets('batch mode unchanged: a waiting bill offline is refused with the old reason',
        (t) async {
      svc.sendBillsMode = SendBillsMode.endOfDay;
      await t.runAsync(() => svc.sendSale(saleParams('SAL-A')));
      final out = <Object?>[];
      await pump(t, (c) => ensureBillOnServer(c, 'SAL-A'), out);
      await press(t);
      expect(out, [false]);
      expect(find.text(SyncService.kNotSentReason), findsOneWidget);
    });

    testWidgets('batch mode unchanged: a waiting bill online is sent, action goes',
        (t) async {
      svc.sendBillsMode = SendBillsMode.endOfDay;
      await t.runAsync(() => svc.sendSale(saleParams('SAL-A')));
      net.online = true;
      final out = <Object?>[];
      await pump(t, (c) => ensureBillOnServer(c, 'SAL-A'), out);
      await press(t);
      expect(out, [true]);
      expect(net.calls, ['process_sale:SAL-A']);
    });
  });

  group('print and share (ensureBillForPrint)', () {
    testWidgets('queued at once, online: sent first, then the web layout (true)',
        (t) async {
      await t.runAsync(() => svc.sendSale(saleParams('SAL-A')));
      net.online = true;
      final out = <Object?>[];
      await pump(t, (c) => ensureBillForPrint(c, 'SAL-A'), out);
      await press(t);
      expect(out, [true]);
      expect(net.calls, ['process_sale:SAL-A']);
    });

    testWidgets('queued at once, offline: prints from this phone (null), nothing refused',
        (t) async {
      await t.runAsync(() => svc.sendSale(saleParams('SAL-A')));
      final out = <Object?>[];
      await pump(t, (c) => ensureBillForPrint(c, 'SAL-A'), out);
      await press(t);
      expect(out, [null]);
      expect(net.calls, isEmpty);
      expect(find.byKey(const Key('bill-not-sent')), findsNothing);
    });

    testWidgets('refused bill: not printed, the refusal shows', (t) async {
      await t.runAsync(() => svc.sendSale(saleParams('SAL-A')));
      net.online = true;
      net.refuse['SAL-A'] = 'Not enough stock for Salt';
      final out = <Object?>[];
      await pump(t, (c) => ensureBillForPrint(c, 'SAL-A'), out);
      await press(t);
      expect(out, [false]);
      expect(find.textContaining('The server refused bill SAL-A'), findsOneWidget);
    });

    testWidgets('batch mode unchanged: waiting bill offline is refused as before',
        (t) async {
      svc.sendBillsMode = SendBillsMode.endOfDay;
      await t.runAsync(() => svc.sendSale(saleParams('SAL-A')));
      final out = <Object?>[];
      await pump(t, (c) => ensureBillForPrint(c, 'SAL-A'), out);
      await press(t);
      expect(out, [false]);
      expect(find.text(SyncService.kNotSentReason), findsOneWidget);
    });

    testWidgets('a bill on the server already: true, no call', (t) async {
      net.online = true;
      await t.runAsync(() => svc.sendSale(saleParams('SAL-A')));
      net.calls.clear();
      final out = <Object?>[];
      await pump(t, (c) => ensureBillForPrint(c, 'SAL-A'), out);
      await press(t);
      expect(out, [true]);
      expect(net.calls, isEmpty);
    });
  });

  group('delete bill sheet', () {
    Future<_Api> open(WidgetTester t) async {
      t.view.physicalSize = const Size(360, 1400);
      t.view.devicePixelRatio = 1.0;
      addTearDown(t.view.reset);
      final api = _Api(net);
      await t.pumpWidget(ProviderScope(
        overrides: [
          syncServiceProvider.overrideWithValue(_SheetSync(net)),
          moneyActionsProvider.overrideWithValue(api),
          tenantContextProvider.overrideWith((ref) async => _owner),
        ],
        child: const MaterialApp(
          home: Scaffold(body: DeleteBillSheet(bill: BillTarget(saleId: 'SAL-A', name: 'SAL-A'))),
        ),
      ));
      // Fake time (a real wait would let google_fonts try the network).
      for (var i = 0; i < 40; i++) {
        await t.pump(const Duration(milliseconds: 50));
      }
      return api;
    }

    testWidgets('queued at once, offline: the sentence, the server is not asked',
        (t) async {
      final api = await open(t);
      expect(find.text('This bill is still being saved. Try again in a moment.'),
          findsOneWidget);
      expect(find.textContaining('already deleted'), findsNothing);
      expect(api.reads, isEmpty);
      expect(net.calls, isEmpty);
    });

    testWidgets('queued at once, online: sent first, then the real preview',
        (t) async {
      net.online = true;
      final api = await open(t);
      expect(net.calls, ['process_sale:SAL-A']);
      expect(api.reads, ['SAL-A']);
      expect(find.textContaining('already deleted'), findsNothing);
      expect(find.textContaining('still being saved'), findsNothing);
    });
  });

  test('every server action on the bill screen goes through a guard', () {
    final src = File('lib/features/invoices/presentation/invoice_detail_screen.dart')
        .readAsStringSync();
    String body(String name) {
      final i = src.indexOf('Future<void> $name(');
      expect(i, greaterThan(0), reason: name);
      return src.substring(i, i + 400);
    }

    for (final f in ['_share', '_print', '_sharePosReceipt', '_printPosReceipt']) {
      expect(body(f), contains('ensureBillForPrint('), reason: f);
    }
    for (final f in ['_enqueueIrn', '_convertToInvoice', '_retryUpiPayment', '_showPaymentSheet']) {
      expect(body(f), contains('ensureBillOnServer('), reason: f);
    }
  });
}
