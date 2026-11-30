// A client statement is never built while that client's bills wait on this
// phone: they are sent first, in order; if that fails, the reason is shown
// with Send now / Try again, and no statement is made.

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/sync/bill_guard.dart';
import 'package:mobile_app/core/sync/sync_modes.dart';

import 'support/fake_sync_transport.dart';

Map<String, dynamic> sale(String id, String? client) =>
    {...saleParams(id, method: 'CREDIT'), 'p_shop_id': client};

void main() {
  late AppDatabase db;
  late FakeSyncTransport net;
  late SyncService svc;

  setUp(() {
    db = AppDatabase.connect(NativeDatabase.memory());
    net = FakeSyncTransport(online: true);
    svc = SyncService(db, transport: net, autoStart: false)
      ..sendBillsMode = SendBillsMode.endOfDay;
  });
  tearDown(() async {
    svc.dispose();
    await db.close();
  });

  test("the client's waiting bills are sent first, in order", () async {
    await svc.sendSale(sale('SAL-1', 'C1'));
    await svc.sendSale(sale('SAL-2', 'C2'));
    await svc.sendSale(sale('SAL-3', 'C1'));
    await svc.sendSale(sale('SAL-4', 'C2'));
    expect(await sendClientBillsBeforeStatement(svc, 'C1'), isNull);
    // SAL-2 was queued before SAL-3, so it goes too, to keep the order.
    expect(net.calls, ['process_sale:SAL-1', 'process_sale:SAL-2', 'process_sale:SAL-3']);
    expect((await svc.waitingBills()).map((b) => b.saleId), ['SAL-4']);
  });

  test('no waiting bills: nothing is sent, the statement goes ahead', () async {
    await svc.sendSale(sale('SAL-9', 'C2'));
    expect(await sendClientBillsBeforeStatement(svc, 'C1'), isNull);
    expect(net.calls, isEmpty);
  });

  test('offline: the plain reason, the bills still waiting', () async {
    await svc.sendSale(sale('SAL-1', 'C1'));
    net.online = false;
    expect(await sendClientBillsBeforeStatement(svc, 'C1'), SyncService.kNotSentReason);
    expect(await svc.waitingBillCount(), 1);
    net.online = true; // Send now
    expect(await sendClientBillsBeforeStatement(svc, 'C1'), isNull);
    expect(net.recorded.keys, ['SAL-1']);
  });

  test("refused by the server: the server's reason", () async {
    await svc.sendSale(sale('SAL-1', 'C1'));
    net.refuse['SAL-1'] = 'Credit limit exceeded for this client';
    final reason = await sendClientBillsBeforeStatement(svc, 'C1');
    expect(reason, startsWith('The server refused bill SAL-1'));
    expect(reason, contains('Credit limit'));
  });

  testWidgets('the dialog: reason, Not now, Send now / Try again', (tester) async {
    bool? again;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async =>
              again = await showStatementBillsNotSent(context, SyncService.kNotSentReason),
          child: const Text('PDF'),
        ),
      ),
    ));
    await tester.tap(find.text('PDF'));
    await tester.pumpAndSettle();
    expect(find.textContaining(SyncService.kNotSentReason), findsOneWidget);
    expect(find.textContaining('The statement would leave them out'), findsOneWidget);
    await tester.tap(find.text('Send now'));
    await tester.pumpAndSettle();
    expect(again, isTrue);

    await tester.tap(find.text('PDF'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Not now'));
    await tester.pumpAndSettle();
    expect(again, isFalse);
  });

  testWidgets('after a refusal the button says Try again', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => showStatementBillsNotSent(context, 'The server refused bill SAL-1: x',
              refused: true),
          child: const Text('PDF'),
        ),
      ),
    ));
    await tester.tap(find.text('PDF'));
    await tester.pumpAndSettle();
    expect(find.text('Try again'), findsOneWidget);
  });
}
