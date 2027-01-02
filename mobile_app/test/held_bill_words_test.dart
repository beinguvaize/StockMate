// What a bill held on purpose (Send my bills) says while it waits: amber and
// "Waiting to send" in the sales list, never the red "Not sent", and one bill
// is counted as 1 although its "amount received" is a second job behind it.

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/realtime_sync.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart' show connectivityProvider;
import 'package:mobile_app/core/design/bl_widgets.dart';
import 'package:mobile_app/core/sync/bill_sender.dart';
import 'package:mobile_app/core/sync/sync_control.dart';
import 'package:mobile_app/core/sync/sync_modes.dart';
import 'package:mobile_app/core/sync/sync_ui.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/sales_screen.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;

import 'support/fake_sync_transport.dart';
import 'sync_settings_ui_test.dart' show QuietSyncService, t0;

class _Sender extends BillSender {
  _Sender(super.sync, this.m, {this.next, this.sending = false});
  final SendBillsMode m;
  final DateTime? next;
  final bool sending;
  @override
  SendBillsMode get mode => m;
  @override
  DateTime? get nextSendAt => next;
  @override
  bool get isSending => sending;
}

class _Lists extends Fake implements RealtimeSync {
  @override
  Future<bool> syncNow({bool cache = false}) async => true;
}

void main() {
  late AppDatabase db;
  late FakeSyncTransport net;

  setUp(() {
    db = AppDatabase.connect(NativeDatabase.memory());
    net = FakeSyncTransport(online: true);
  });
  tearDown(() => db.close());

  group('one bill is one thing waiting', () {
    late SyncService svc;
    late ProviderContainer c;
    setUp(() {
      svc = SyncService(db, transport: net, autoStart: false);
      c = ProviderContainer(overrides: [
        databaseProvider.overrideWithValue(db),
        syncServiceProvider.overrideWithValue(svc),
        realtimeSyncProvider.overrideWithValue(_Lists()),
      ]);
    });
    tearDown(() {
      c.dispose();
      svc.dispose();
    });

    /// As New sale does: the bill, then what the customer handed over.
    Future<void> sell(String id) async {
      await svc.sendSale(saleParams(id));
      await svc.updateOnlineOrQueue('sales', id, {'amount_received': 100});
    }

    Future<int> followUps() {
      c.invalidate(billFollowUpCountProvider);
      return c.read(billFollowUpCountProvider.future);
    }

    Future<Map<String, bool>> onPhone() {
      c.invalidate(billsOnPhoneProvider);
      return c.read(billsOnPhoneProvider.future);
    }

    test('held: 2 jobs, 1 of them only the amount received on that bill', () async {
      svc.sendBillsMode = SendBillsMode.endOfDay;
      await sell('SAL-1');
      expect(await svc.pendingCount(), 2);
      expect(await svc.waitingBillCount(), 1);
      expect(await followUps(), 1);
      expect(await onPhone(), {'SAL-1': true});
      final r = await c.read(syncActionsProvider).syncNow();
      expect((r.left, r.head), (0, null), reason: 'nothing else is owed');
      expect(net.calls, isEmpty, reason: 'Sync now does not send a held bill');
    });

    test('at once without internet: the same bill is 1, not 2', () async {
      net.online = false;
      await sell('SAL-1');
      expect(await svc.pendingCount(), 2);
      expect(await followUps(), 1);
      expect(await onPhone(), {'SAL-1': false});
      expect((await c.read(syncActionsProvider).syncNow()).left, 1);
    });

    test('another change is still counted, and so is a bill already sent', () async {
      svc.sendBillsMode = SendBillsMode.endOfDay;
      await sell('SAL-1');
      net.online = false;
      await svc.updateOnlineOrQueue('sales', 'SAL-OLD', {'amount_received': 5});
      await svc.upsertOnlineOrQueue('clients', {'id': 'C1'});
      expect(await svc.pendingCount(), 4);
      expect(await followUps(), 1);
    });

    test('a bill the server refused is not counted here', () async {
      net.refuse['SAL-1'] = 'No stock';
      net.online = false;
      await sell('SAL-1');
      net.online = true;
      await svc.sync(force: true);
      expect(await svc.failedCount(), 1);
      expect(await followUps(), 0);
      expect(await onPhone(), isEmpty);
    });

    test('sent: nothing is left', () async {
      svc.sendBillsMode = SendBillsMode.endOfDay;
      await sell('SAL-1');
      await svc.flushWaitingBills();
      expect(await svc.pendingCount(), 0);
      expect(await followUps(), 0);
      expect(await onPhone(), isEmpty);
    });
  });

  group('the line under the bill in the sales list', () {
    Future<(String, Color?)> line(WidgetTester t,
        {String state = 'pending',
        Map<String, bool> onPhone = const {'SAL-1': true},
        SendBillsMode mode = SendBillsMode.endOfDay,
        DateTime? next,
        bool sending = false,
        bool offline = false}) async {
      final svc = QuietSyncService(db, transport: net, autoStart: false);
      await t.pumpWidget(ProviderScope(
        key: UniqueKey(),
        overrides: [
          billsOnPhoneProvider.overrideWith((ref) => Stream.value(onPhone)),
          billSenderProvider
              .overrideWith((ref) => _Sender(svc, mode, next: next, sending: sending)),
          connectivityProvider.overrideWith((ref) =>
              Stream.value(offline ? ConnectivityResult.none : ConnectivityResult.wifi)),
          minuteTickProvider.overrideWith((ref) => Stream.value(t0)),
        ],
        child: MaterialApp(
            home: UnsentBillLine(Sale.fromJson({'id': 'SAL-1', '_sync': state}))),
      ));
      await t.pump();
      await t.pump();
      final w = t.widget<Text>(find.byType(Text));
      svc.dispose();
      return (w.data!, w.style!.color);
    }

    testWidgets('held: it waits, in amber', (t) async {
      expect(await line(t), ('Waiting to send', Bl.amberDeep));
      for (final m in [SendBillsMode.tenMinutes, SendBillsMode.hour]) {
        expect(await line(t, mode: m, next: t0.add(const Duration(minutes: 4))),
            ('Waiting to send · sends in 4 min', Bl.amberDeep));
      }
      expect(await line(t, offline: true), ('Waiting to send · no internet', Bl.amberDeep));
    });

    testWidgets('while it is being sent, and until the list is read again: Syncing', (t) async {
      expect(await line(t, onPhone: {'SAL-1': false}, sending: true), ('Syncing', Bl.amberDeep));
      expect(await line(t, onPhone: {}), ('Syncing', Bl.amberDeep));
    });

    testWidgets('refused, or not sent for want of internet: red, as before', (t) async {
      const red = ('Not sent · tap to retry', Bl.red);
      expect(await line(t, state: 'refused'), red);
      expect(await line(t, state: 'refused', onPhone: {}), red);
      expect(await line(t, mode: SendBillsMode.atOnce, onPhone: {'SAL-1': false}, offline: true), red);
      // Left from "At once" when the shop changed to a later send.
      expect(await line(t, onPhone: {'SAL-1': false}), red);
    });
  });
}
