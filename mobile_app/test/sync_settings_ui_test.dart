// Every drawn state of the sync settings (canvas sync-01 … sync-12, sync-06
// withdrawn): the two Settings rows (owner and staff-locked), both sheets
// (with Live locked and the amber blocks), the home line variants, the bill
// waiting on this phone, and the sign-out / Close Day confirm with both of
// its outcomes.

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/database/sync_status_pill.dart'
    show connectivityProvider, pendingSyncCountProvider;
import 'package:mobile_app/core/sync/bill_sender.dart';
import 'package:mobile_app/core/sync/sync_control.dart'
    show billFollowUpCountProvider, refusedBillCountProvider;
import 'package:mobile_app/core/sync/shop_sync_settings.dart';
import 'package:mobile_app/core/sync/sync_strings.dart';
import 'package:mobile_app/core/sync/sync_ui.dart';
import 'package:mobile_app/features/dashboard/presentation/widgets/dash_canvas.dart';
import 'package:mobile_app/core/design/bl_widgets.dart' show BlRoundButton;
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/invoices/presentation/invoice_detail_screen.dart';
import 'package:mobile_app/features/refunds/data/refund_rules.dart'
    show kReturnBeforeDispatchText;
import 'package:mobile_app/features/returns/presentation/sales_return_form_screen.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart'
    show billFulfillmentProvider;
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:mobile_app/features/settings/presentation/settings_screen.dart';
import 'package:mobile_app/features/settings/presentation/sync_settings_sheets.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/main.dart' show databaseProvider, syncServiceProvider;
import 'package:shared_preferences/shared_preferences.dart';

import 'shop_sync_settings_test.dart' show FakeStore, ctxFor;
import 'support/fake_sync_transport.dart';

/// A BillSender whose numbers the test sets (no database work in fake time).
class FakeBillSender extends BillSender {
  FakeBillSender(super.sync);
  int count = 0;
  DateTime? next;
  bool fail = false;
  int sends = 0;
  @override
  int get pendingBillCount => count;
  @override
  DateTime? get nextSendAt => next;
  @override
  Future<FlushResult> flushNow() async {
    sends++;
    if (fail) return const FlushResult(notSent: 1);
    count = 0;
    notifyListeners();
    return const FlushResult(sent: 1);
  }

  @override
  Future<void> sendAllOrThrow() async {
    sends++;
    if (fail) throw const BillNotSentException(SyncService.kNotSentReason);
    count = 0;
  }
}

/// The outbox, without drift's watched queries (they need real time).
class QuietSyncService extends SyncService {
  QuietSyncService(super.db, {super.transport, super.autoStart});
  @override
  Stream<int> watchFailedCount() => Stream.value(0);
  @override
  Stream<int> watchPendingCount() => Stream.value(0);
  @override
  Stream<int> watchWaitingBillCount() => Stream.value(0);
  @override
  Stream<int> watchUnsyncedSaleCount() => Stream.value(0);

  /// What the confirm reads.
  List<WaitingBill> bills = [];
  @override
  Future<List<WaitingBill>> waitingBills() async => bills;
}

final t0 = DateTime(2026, 11, 29, 16, 52);

/// testWidgets, then the tree is taken down and drift's close timer is let
/// run (a watched query schedules one when its listener goes).
void testUi(String name, Future<void> Function(WidgetTester) body) =>
    testWidgets(name, (tester) async {
      await body(tester);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(milliseconds: 1));
    });

void main() {
  late AppDatabase db;
  late QuietSyncService svc;
  late FakeBillSender sender;
  late FakeStore store;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.connect(NativeDatabase.memory());
    svc = QuietSyncService(db, transport: FakeSyncTransport(online: true), autoStart: false);
    sender = FakeBillSender(svc);
    store = FakeStore();
  });
  tearDown(() async {
    svc.dispose();
    await db.close();
  });

  List<Override> base(
    TenantContext ctx, {
    ShopSyncSettings settings = ShopSyncSettings.defaults,
    bool offline = false,
    int pending = 0,
    DateTime? lastRefresh,
    Set<String> waitingIds = const {},
  }) =>
      [
        tenantContextProvider.overrideWith((ref) async => ctx),
        shopSettingsStoreProvider.overrideWithValue(store),
        shopSyncSettingsProvider.overrideWith((ref) => Stream.value(settings)),
        databaseProvider.overrideWithValue(db),
        syncServiceProvider.overrideWithValue(svc),
        billSenderProvider.overrideWith((ref) => sender),
        connectivityProvider.overrideWith((ref) =>
            Stream.value(offline ? ConnectivityResult.none : ConnectivityResult.wifi)),
        pendingSyncCountProvider.overrideWith((ref) => Stream.value(pending)),
        refusedBillCountProvider.overrideWith((ref) => Stream.value(0)),
        billFollowUpCountProvider.overrideWith((ref) => Stream.value(0)),
        minuteTickProvider.overrideWith((ref) => Stream.value(t0)),
        lastRefreshProvider.overrideWith((ref) => Stream.value(lastRefresh)),
        waitingBillIdsProvider.overrideWith((ref) => Stream.value(waitingIds)),
        businessProfileProvider.overrideWith((ref) async => null),
        clientsProvider.overrideWith((ref) async => const []),
      ];

  Future<void> pump(WidgetTester tester, Widget w, List<Override> o) async {
    await tester.pumpWidget(ProviderScope(
        overrides: o, child: MaterialApp(home: Scaffold(body: w))));
    await tester.pump();
    await tester.pump();
  }

  final owner = ctxFor(['OWNER']);
  final staff = ctxFor(['STAFF']);

  group('Settings rows (sync-01, sync-07, sync-05)', () {
    testUi('owner: both rows with their choice and New', (tester) async {
      await pump(tester, const SettingsScreen(), base(owner));
      expect(find.text(SyncStrings.syncRow), findsOneWidget);
      expect(find.text(SyncStrings.sendRow), findsOneWidget);
      expect(find.text('Every 10 minutes'), findsOneWidget);
      expect(find.text('At once'), findsOneWidget);
      expect(find.text('NEW'), findsNWidgets(2));
    });

    testUi('owner: Every hour picked shows on the row (sync-03, sync-09)', (tester) async {
      await pump(
          tester,
          const SettingsScreen(),
          base(owner,
              settings: const ShopSyncSettings(
                  storedSyncMode: SyncMode.hour, sendBillsMode: SendBillsMode.tenMinutes)));
      expect(find.text('Every hour'), findsOneWidget);
      expect(find.text('Every 10 minutes'), findsOneWidget);
    });

    testUi('staff: both rows locked, set by the owner; tap asks the owner', (tester) async {
      await pump(tester, const SettingsScreen(), base(staff));
      expect(find.text('Every 10 minutes · set by the owner'), findsOneWidget);
      expect(find.text('At once · set by the owner'), findsOneWidget);
      expect(find.text('NEW'), findsNothing);
      await tester.tap(find.byKey(const Key('settings-sync-row')));
      await tester.pump();
      expect(find.text(SyncStrings.askOwner), findsOneWidget);
      expect(find.byType(SyncModeSheet), findsNothing);
    });
  });

  testUi('Credits: the whole Open Food Facts line shows, never cut off', (tester) async {
    await pump(tester, const SettingsScreen(), base(owner));
    final credit = find.text(
        'Some product names come from Open Food Facts (openfoodfacts.org), under the Open Database Licence.');
    expect(credit, findsOneWidget);
    expect(find.text('Product names'), findsOneWidget);
    expect(tester.renderObject<RenderParagraph>(find.descendant(of: credit, matching: find.byType(RichText))).didExceedMaxLines, isFalse);
  });

  group('Sync sheet (sync-02, sync-03)', () {
    testUi('Live is shown locked and cannot be chosen; 10 minutes recommended', (tester) async {
      await pump(tester, const SyncModeSheet(), base(owner));
      expect(find.text(SyncStrings.live), findsOneWidget);
      expect(find.text(SyncStrings.liveLocked), findsOneWidget);
      expect(find.text(SyncStrings.recommended), findsOneWidget);
      expect(find.text(SyncStrings.syncLabel(SyncMode.manual)), findsOneWidget);
      expect(find.textContaining(SyncStrings.syncNoteBold, findRichText: true), findsOneWidget);
      expect(find.textContaining(SyncStrings.syncHourWarnBold, findRichText: true), findsNothing);
      await tester.tap(find.byKey(const Key('sync-option-live')));
      await tester.pump();
      expect(store.writes, isEmpty);
    });

    testUi('a choice applies on tap (no Save)', (tester) async {
      await pump(tester, const SyncModeSheet(), base(owner));
      await tester.tap(find.byKey(const Key('sync-option-hour')));
      await tester.pump();
      expect(store.writes, ['sync_mode=hour']);
    });

    testUi('note at once: bills always saved to the server straight away', (tester) async {
      await pump(tester, const SyncModeSheet(), base(owner));
      expect(
          find.textContaining(
              'Your own bills are always saved to the server straight away. Pull down on any screen to get the latest at once.',
              findRichText: true),
          findsOneWidget);
    });

    testUi('note in a batch mode: saved on this phone, sent as set', (tester) async {
      for (final m in [SendBillsMode.tenMinutes, SendBillsMode.hour, SendBillsMode.endOfDay]) {
        await pump(tester, const SyncModeSheet(),
            base(owner, settings: ShopSyncSettings(sendBillsMode: m)));
        expect(
            find.textContaining(
                'Your own bills are saved on this phone at once and sent to the server as set in Send my bills. Pull down on any screen to get the latest at once.',
                findRichText: true),
            findsOneWidget);
        expect(find.textContaining(SyncStrings.syncNoteBold, findRichText: true), findsNothing);
        await tester.pumpWidget(const SizedBox());
      }
    });

    testUi('every hour: the amber line is shown', (tester) async {
      await pump(tester, const SyncModeSheet(),
          base(owner, settings: const ShopSyncSettings(storedSyncMode: SyncMode.hour)));
      expect(find.textContaining(SyncStrings.syncHourWarnBold, findRichText: true), findsOneWidget);
    });

    testUi('a stored live shows as Every 10 minutes picked', (tester) async {
      await pump(tester, const SyncModeSheet(),
          base(owner, settings: const ShopSyncSettings(storedSyncMode: SyncMode.live)));
      final ten = tester.widget<Semantics>(find
          .descendant(
              of: find.byKey(const Key('sync-option-ten_minutes')),
              matching: find.byType(Semantics))
          .first);
      expect(ten.properties.selected, isTrue);
    });
  });

  group('Send-bills sheet (sync-08, sync-09)', () {
    testUi('At once (Safest) picked: no amber block', (tester) async {
      await pump(tester, const SendBillsModeSheet(), base(owner));
      expect(find.text(SyncStrings.safest), findsOneWidget);
      expect(find.text(SyncStrings.sendLabel(SendBillsMode.endOfDay)), findsOneWidget);
      expect(find.textContaining('With ', findRichText: true), findsNothing);
      expect(find.textContaining(SyncStrings.sendNoteBold, findRichText: true), findsOneWidget);
    });

    testUi('Every 10 minutes picked: the three consequences', (tester) async {
      await pump(tester, const SendBillsModeSheet(),
          base(owner, settings: const ShopSyncSettings(sendBillsMode: SendBillsMode.tenMinutes)));
      expect(find.textContaining('With Every 10 minutes:', findRichText: true), findsOneWidget);
      expect(
          find.textContaining('A lost or broken phone loses bills', findRichText: true),
          findsOneWidget);
    });

    testUi('a choice applies on tap', (tester) async {
      await pump(tester, const SendBillsModeSheet(), base(owner));
      await tester.tap(find.byKey(const Key('send-option-end_of_day')));
      await tester.pump();
      expect(store.writes, ['send_bills_mode=end_of_day']);
    });
  });

  group('Home line (sync-04, sync-10; one control since phsync-01)', () {
    Widget header({VoidCallback? onRefresh}) =>
        DashHeader(onMenu: () {}, onBell: () {}, onRefresh: onRefresh);

    String line(WidgetTester t) => t.widget<Text>(find.byKey(const Key('dash-sync-line'))).data!;

    testUi('timed mode: Owner · Updated 6 min ago (Refresh is in the sheet)', (tester) async {
      await pump(tester, header(onRefresh: () {}),
          base(owner, lastRefresh: t0.subtract(const Duration(minutes: 6))));
      expect(line(tester), 'Owner · Updated 6 min ago');
      expect(find.byKey(const Key('dash-sync-action-Refresh')), findsNothing);
    });

    testUi('manual: the line stays Owner · Synced', (tester) async {
      await pump(tester, header(),
          base(owner,
              settings: const ShopSyncSettings(storedSyncMode: SyncMode.manual),
              lastRefresh: t0));
      expect(line(tester), 'Owner · Synced');
    });

    testUi('bills waiting: N bills waiting · sends in M min (Send now is in the sheet)',
        (tester) async {
      sender
        ..count = 7
        ..next = t0.add(const Duration(minutes: 4));
      await pump(tester, header(), base(owner, pending: 7, lastRefresh: t0));
      expect(line(tester), '7 bills waiting · sends in 4 min');
      expect(find.textContaining('Synced'), findsNothing);
      expect(find.byKey(const Key('dash-sync-action-Send now')), findsNothing);
    });

    // phoff-01: offline, the line says how long the phone can stay offline;
    // the waiting count moves to the pill and the sheet.
    testUi('bills waiting, offline: the days left lead', (tester) async {
      sender.count = 7;
      await pump(tester, header(), base(owner, offline: true, pending: 7));
      expect(line(tester), 'Offline · 30 days left');
    });
  });

  group('Bill waiting on this phone (sync-11)', () {
    Invoice bill() => Invoice(
          id: 'SAL-4268',
          grandTotal: 3750,
          paymentStatus: 'UNPAID',
          paymentMethod: 'CREDIT',
          clientName: 'Ravi Kumar',
          items: const [
            {'name': 'Sugar 1 kg', 'quantity': 10, 'rate': 46},
          ],
        );

    testUi('marked Not sent yet; Print/Share closed; Send now', (tester) async {
      sender.next = t0.add(const Duration(minutes: 4));
      await pump(tester, InvoiceDetailScreen(invoice: bill()),
          base(owner, waitingIds: {'SAL-4268'}));
      expect(find.text(SyncStrings.notSentYet), findsOneWidget);
      expect(find.text(SyncStrings.savedOnPhone), findsOneWidget);
      expect(find.text('Sends in 4 min. Send now to print or share.'), findsOneWidget);
      expect(find.text(SyncStrings.printShareLater), findsOneWidget);
      expect(find.text(SyncStrings.gstAfterSend), findsOneWidget);
      expect(find.byKey(const Key('bill-send-now')), findsOneWidget);
      expect(find.text('Record payment'), findsNothing);
    });

    testUi('after the send the screen is back to normal, same screen', (tester) async {
      final ids = StreamController<Set<String>>();
      final o = base(owner)
        ..removeWhere((x) => false)
        ..add(waitingBillIdsProvider.overrideWith((ref) => ids.stream));
      await tester.pumpWidget(ProviderScope(
          overrides: o, child: MaterialApp(home: InvoiceDetailScreen(invoice: bill()))));
      ids.add({'SAL-4268'});
      await tester.pump();
      await tester.pump();
      expect(find.text(SyncStrings.notSentYet), findsOneWidget);
      ids.add(<String>{});
      await tester.pump();
      await tester.pump();
      expect(find.text(SyncStrings.notSentYet), findsNothing);
      expect(find.text(SyncStrings.printShareLater), findsNothing);
      expect(find.text('Record payment'), findsOneWidget);
      expect(find.byType(InvoiceDetailScreen), findsOneWidget);
      await ids.close();
    });

    testUi('a voided bill, payment status PENDING: marked Voided, no payment offered', (tester) async {
      final voided = Invoice.fromSale(Sale.fromJson(const {
        'id': 'SAL-4268', 'paymentMethod': 'UPI', 'paymentStatus': 'PENDING', 'totalAmount': 3750, 'paidAmount': 0,
        'voided_at': '2026-12-20T10:00:00Z',
        'items': [{'name': 'Sugar 1 kg', 'quantity': 10, 'rate': 46}],
      }));
      await pump(tester, InvoiceDetailScreen(invoice: voided), base(owner));
      expect(find.text('Voided'), findsWidgets);
      expect(find.text('Record payment'), findsNothing);
      expect(find.text('Pending'), findsNothing);
    });

    for (final (what, paid, status) in [('part paid', 1000, 'PARTIAL'), ('unpaid', 0, 'UNPAID')]) {
      testUi('a $what bill, voided, with a due date: nothing due on the screen', (tester) async {
        Invoice inv(String s) => Invoice.fromJson({
              'id': 'INV-4268', 'invoice_number': 'N1', 'grand_total': 3750, 'paid_amount': paid, 'payment_status': status,
              'status': s, 'invoice_date': '2026-12-20', 'due_date': '2026-12-30',
              'items': [{'name': 'Sugar 1 kg', 'quantity': 10, 'rate': 46}],
            });
        await pump(tester, InvoiceDetailScreen(invoice: inv('CANCELLED')), base(owner));
        expect(find.text('Voided'), findsWidgets);
        for (final w in ['balance', 'Balance due', 'Due ']) {
          expect(find.textContaining(w), findsNothing, reason: w);
        }
        await pump(tester, InvoiceDetailScreen(key: UniqueKey(), invoice: inv('ISSUED')), base(owner));
        expect(find.textContaining('balance'), findsWidgets);
        expect(find.textContaining('Due '), findsOneWidget);
        expect(find.text('Balance due (this bill)'), paid > 0 ? findsOneWidget : findsNothing);
      });
    }

    for (final irn in ['NONE', 'FAILED', 'NOT_APPLICABLE']) {
      testUi('IRN $irn: asked for on a live invoice, not on a cancelled one', (tester) async {
        final ask = irn == 'FAILED' ? 'Retry' : 'Generate';
        for (final (s, there) in [('ISSUED', findsWidgets), ('CANCELLED', findsNothing)]) {
          await pump(tester, InvoiceDetailScreen(key: UniqueKey(), invoice: Invoice.fromJson({
                'id': 'INV-4268', 'invoice_number': 'N1', 'grand_total': 3750, 'paid_amount': 0, 'payment_status': 'UNPAID',
                'status': s, 'irn_status': irn, 'invoice_date': '2026-12-20',
                'items': [{'name': 'Sugar 1 kg', 'quantity': 10, 'rate': 46}],
              })), base(owner));
          expect(find.text('E-invoice IRN'), findsOneWidget);
          expect(find.textContaining(ask), there, reason: s);
        }
      });
    }

    testUi('a cancelled invoice can be printed, not shared', (tester) async {
      for (final (s, there) in [('ISSUED', findsOneWidget), ('CANCELLED', findsNothing)]) {
        await pump(tester, InvoiceDetailScreen(key: UniqueKey(), invoice: Invoice.fromJson({
              'id': 'INV-4268', 'invoice_number': 'N1', 'grand_total': 3750, 'paid_amount': 0, 'payment_status': 'UNPAID',
              'status': s, 'invoice_date': '2026-12-20',
              'items': [{'name': 'Sugar 1 kg', 'quantity': 10, 'rate': 46}],
            })), base(owner));
        Finder button(String label) => find.byWidgetPredicate((w) => w is BlRoundButton && w.label == label);
        expect(button('Share invoice'), there, reason: s);
        expect(find.text('Share receipt'), there, reason: s);
        expect(button('Print invoice'), findsOneWidget, reason: s);
        expect(find.text('Counter receipt'), findsOneWidget, reason: s);
      }
    });

    testUi('a bill that is not waiting looks exactly as before', (tester) async {
      await pump(tester, InvoiceDetailScreen(invoice: bill()), base(owner));
      expect(find.text(SyncStrings.notSentYet), findsNothing);
      expect(find.text('Issue a tax invoice for this sale'), findsOneWidget);
    });
  });

  group('Return on a Delivery bill not dispatched yet (20270193)', () {
    Invoice bill({String? status, String id = 'SAL-D1', String? saleId}) =>
        Invoice(
          id: id,
          saleId: saleId,
          grandTotal: 920,
          paymentStatus: 'UNPAID',
          paymentMethod: 'CREDIT',
          clientName: 'Ravi Kumar',
          fulfillmentStatus: status,
          items: const [
            {'name': 'Sugar 1 kg', 'quantity': 20, 'rate': 46},
          ],
        );

    testUi('pending dispatch: Process return closed, the reason shown',
        (tester) async {
      await pump(tester,
          InvoiceDetailScreen(invoice: bill(status: 'PENDING_DISPATCH')),
          base(owner));
      expect(find.byKey(const Key('bill-return-held')), findsOneWidget);
      expect(find.text(kReturnBeforeDispatchText), findsOneWidget);
      // Tapping the closed button opens nothing.
      await tester.tap(find.text('Process return'), warnIfMissed: false);
      await tester.pump();
      expect(find.byType(SalesReturnFormScreen), findsNothing);
      // Payment is unaffected.
      expect(find.text('Record payment'), findsOneWidget);
    });

    testUi('a normal bill: Process return offered, no reason', (tester) async {
      for (final status in ['FULFILLED', 'DISPATCHED']) {
        await pump(tester, InvoiceDetailScreen(invoice: bill(status: status)),
            base(owner));
        expect(find.text('Process return'), findsOneWidget);
        expect(find.byKey(const Key('bill-return-held')), findsNothing);
        expect(find.text(kReturnBeforeDispatchText), findsNothing);
      }
    });

    testUi('a voided bill: no return and no tax invoice on it', (tester) async {
      Invoice sale(String status) => Invoice(
            id: 'SAL-D1', grandTotal: 920, paymentStatus: status,
            fulfillmentStatus: 'FULFILLED', clientName: 'Ravi Kumar',
            items: const [{'name': 'Sugar 1 kg', 'quantity': 20, 'rate': 46}],
          );
      for (final s in ['VOIDED', 'VOID', 'CANCELLED']) {
        await pump(tester, InvoiceDetailScreen(key: UniqueKey(), invoice: sale(s)), base(owner));
        expect(find.text('Process return'), findsNothing, reason: s);
        expect(find.text('Issue a tax invoice for this sale'), findsNothing, reason: s);
        expect(find.text('Record payment'), findsNothing, reason: s);
      }
      await pump(tester, InvoiceDetailScreen(key: UniqueKey(), invoice: sale('PAID')), base(owner));
      expect(find.text('Process return'), findsOneWidget);
      expect(find.text('Issue a tax invoice for this sale'), findsOneWidget);
    });

    testUi('an invoices row: the status is read from its bill', (tester) async {
      final asked = <String>[];
      await pump(
          tester,
          InvoiceDetailScreen(
              invoice: bill(id: 'INV-D1', saleId: 'SAL-D9')),
          [
            ...base(owner),
            billFulfillmentProvider.overrideWith((ref, id) async {
              asked.add(id);
              return 'PENDING_DISPATCH';
            }),
          ]);
      expect(asked, ['SAL-D9']);
      expect(find.byKey(const Key('bill-return-held')), findsOneWidget);
      expect(find.text(kReturnBeforeDispatchText), findsOneWidget);
    });

    testUi('status unknown (cannot be read): offered as before',
        (tester) async {
      await pump(
          tester,
          InvoiceDetailScreen(
              invoice: bill(id: 'INV-D2', saleId: 'SAL-D8')),
          [
            ...base(owner),
            billFulfillmentProvider.overrideWith((ref, id) async => null),
          ]);
      expect(find.text('Process return'), findsOneWidget);
      expect(find.byKey(const Key('bill-return-held')), findsNothing);
      expect(find.text(kReturnBeforeDispatchText), findsNothing);
    });
  });

  group('Sign-out / Close Day confirm (sync-12)', () {
    testUi('the dialog as drawn', (tester) async {
      await pump(
          tester,
          const SendBillsConfirm(count: 7, total: 9640, oldest: 'Today, 4:12 pm'),
          base(owner));
      expect(find.text('7 bills have not been sent. Send them now?'), findsOneWidget);
      expect(find.text(SyncStrings.notSentBodySignOut), findsOneWidget);
      expect(find.text('7 · ₹9,640'), findsOneWidget);
      expect(find.text('Today, 4:12 pm'), findsOneWidget);
      expect(find.text(SyncStrings.notNow), findsOneWidget);
      expect(find.text(SyncStrings.sendNow), findsOneWidget);
    });

    Future<bool?> runConfirm(WidgetTester tester, {required String tap, LeaveReason reason = LeaveReason.signOut}) async {
      svc.bills = [
        WaitingBill(1, 'SAL-1', t0.subtract(const Duration(minutes: 40)), 9000, null),
        WaitingBill(2, 'SAL-2', t0, 640, null),
      ];
      bool? result;
      await tester.pumpWidget(ProviderScope(
        overrides: base(owner),
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(builder: (context, ref, _) => TextButton(
                onPressed: () async =>
                    result = await confirmBillsSentBeforeLeaving(context, ref, reason: reason),
                child: const Text('Leave'))),
          ),
        ),
      ));
      await tester.tap(find.text('Leave'));
      await tester.pumpAndSettle();
      expect(find.text('2 bills have not been sent. Send them now?'), findsOneWidget);
      expect(find.text('2 · ₹9,640'), findsOneWidget);
      await tester.tap(find.text(tap));
      await tester.pumpAndSettle();
      return result;
    }

    testUi('Not now: cancels, stays signed in, nothing sent', (tester) async {
      expect(await runConfirm(tester, tap: SyncStrings.notNow), isFalse);
      expect(sender.sends, 0);
    });

    testUi('Send now, all sent: carries on', (tester) async {
      expect(await runConfirm(tester, tap: SyncStrings.sendNow), isTrue);
      expect(sender.sends, 1);
    });

    testUi('Send now, send fails: stays, with the reason', (tester) async {
      sender.fail = true;
      expect(await runConfirm(tester, tap: SyncStrings.sendNow), isFalse);
      expect(find.text(SyncService.kNotSentReason), findsOneWidget);
    });

    testUi('Close Day wording', (tester) async {
      await pump(
          tester,
          const SendBillsConfirm(
              count: 1, total: 100, oldest: 'Today, 4:12 pm', reason: LeaveReason.closeDay),
          base(owner));
      expect(find.text('1 bill has not been sent. Send it now?'), findsOneWidget);
      expect(find.text(SyncStrings.notSentBodyCloseDay), findsOneWidget);
    });
  });
}
