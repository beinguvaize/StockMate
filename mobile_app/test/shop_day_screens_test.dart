// Day Book, sales return, purchase return and pay-back work on the shop's
// (India) day, not the phone's date: the day they open on, the date they send
// and the latest day their picker allows.
//
// The real screens, with the phone's clock fixed at instants either side of
// India midnight and of the phone's own midnight. Run this file with
// TZ=Asia/Kolkata, America/Halifax and Pacific/Auckland.

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/database/sync_service.dart' show SyncService;
import 'package:mobile_app/main.dart' show syncServiceProvider;
import 'package:mobile_app/core/design/bl_widgets.dart' show BlSlide, BlTap;
import 'package:mobile_app/core/utils/shop_time.dart';
import 'package:mobile_app/features/clients_suppliers/data/models/client.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/providers/crm_provider.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/client_statement_sheet.dart';
import 'package:mobile_app/features/inventory/presentation/providers/inventory_provider.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/settings/presentation/providers/settings_provider.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';
import 'package:mobile_app/features/daybook/presentation/daybook_screen.dart';
import 'package:mobile_app/features/daybook/providers/daybook_providers.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart';
import 'package:mobile_app/features/logistics/presentation/providers/driver_provider.dart'
    show tenantProfileProvider;
import 'package:mobile_app/features/purchases/presentation/purchases_screen.dart' show Purchase;
import 'package:mobile_app/features/refunds/data/client_refund.dart';
import 'package:mobile_app/features/refunds/data/refunds_api.dart';
import 'package:mobile_app/features/refunds/presentation/pay_back_sheet.dart';
import 'package:mobile_app/features/returns/data/repositories/returns_repository.dart';
import 'package:mobile_app/features/returns/presentation/providers/returns_provider.dart';
import 'package:mobile_app/features/returns/presentation/purchase_return_form_screen.dart';
import 'package:mobile_app/features/returns/presentation/sales_return_form_screen.dart';
import 'package:mobile_app/features/reports/presentation/widgets/report_widgets.dart';
import 'package:mobile_app/features/sales/presentation/providers/sales_provider.dart';

/// (name, the instant, the shop's day then)
final _instants = [
  ('a minute before India midnight', DateTime.utc(2026, 3, 10, 18, 29), DateTime(2026, 3, 10)),
  ('a minute after India midnight', DateTime.utc(2026, 3, 10, 18, 31), DateTime(2026, 3, 11)),
  ('a minute before Halifax midnight', DateTime.utc(2026, 3, 11, 2, 59), DateTime(2026, 3, 11)),
  ('a minute after Halifax midnight', DateTime.utc(2026, 3, 11, 3, 1), DateTime(2026, 3, 11)),
  ('a minute before Auckland midnight', DateTime.utc(2026, 3, 10, 10, 59), DateTime(2026, 3, 10)),
  ('a minute after Auckland midnight', DateTime.utc(2026, 3, 10, 11, 1), DateTime(2026, 3, 10)),
];

String _iso(DateTime d) =>
    '${d.year}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

const _ctx = TenantContext(
  userProfile: UserProfile(id: 'U1', email: '', name: 'Owner', roles: ['OWNER'], tenantId: 'T1'),
  tenant: Tenant(id: 'T1', name: 'Shop', slug: 'shop', plan: 'PRO', status: 'ACTIVE'),
);

class _Refunds implements RefundsApi {
  final dates = <String>[];
  @override
  Future<bool> isOnline() async => true;
  @override
  Future<bool> canRefund() async => true;
  @override
  Future<double> refundLimit(String t, String? c, {double? returnValue}) async => returnValue ?? 500;
  @override
  Future<double?> clientBalance(String t, String c) async => 0;
  @override
  Future<void> processReturn({
    required String id, required String tenantId, String? saleId, String? invoiceId,
    String? clientId, String? clientName, required List<Map<String, dynamic>> items,
    required double totalAmount, String? reason, required String date,
    double? refundAmount, String? refundMethod,
  }) async => dates.add(date);
  @override
  Future<Map<String, dynamic>> refundCredit({
    required String id, required String tenantId, required String clientId,
    required double amount, required String method, required String date, String? notes,
  }) async {
    dates.add(date);
    return {'duplicate': false, 'refund_id': id, 'amount': amount, 'method': method, 'credit_left': 0};
  }

  @override
  Future<Map<String, dynamic>?> returnRow(String t, String id) async => null;
  @override
  Future<ClientRefund?> refundRow(String t, String id) async => null;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}

class _Returns implements ReturnsRepository {
  final dates = <String>[];
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #processPurchaseReturn) {
      dates.add(i.namedArguments[#date] as String);
      return Future<void>.value();
    }
    return super.noSuchMethod(i);
  }
}

class _Sync extends Fake implements SyncService {
  @override
  Future<void> ensureBillSent(String saleId) async {}
  @override
  Future<void> ensureSaleOnServer(String saleId,
      {Duration wait = SyncService.kBillSendWait}) async {}
}

class _DayBook implements DaybookRepository {
  final asked = <String>[];
  List<DayBookRecord> records = [];
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #fetchDayBookList) return Future.value(records);
    if (i.memberName == #buildLedger) {
      final date = i.namedArguments[#date] as String;
      asked.add(date);
      return Future.value(DayBookLedger(
          date: date, openingBal: 0, closingBal: 0, isLocked: false, hasOpening: true));
    }
    return super.noSuchMethod(i);
  }
}

Future<void> _pump(WidgetTester t, Widget home, List<Override> overrides) async {
  t.view.physicalSize = const Size(500, 2400);
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.reset);
  await t.pumpWidget(ProviderScope(
    overrides: [tenantContextProvider.overrideWith((ref) async => _ctx), ...overrides],
    child: MaterialApp(home: home),
  ));
  await _settle(t);
}

/// A few frames; not pumpAndSettle, which never ends on a screen with a
/// running indicator.
Future<void> _settle(WidgetTester t) async {
  for (var i = 0; i < 8; i++) {
    await t.pump(const Duration(milliseconds: 150));
  }
}

/// Opens the date picker from [open], checks it allows up to [day] and shows
/// [day] picked, and confirms it.
Future<void> _picker(WidgetTester t, Finder open, DateTime day) async {
  await t.ensureVisible(open);
  await t.tap(open);
  await _settle(t);
  expect(t.takeException(), isNull);
  final d = t.widget<DatePickerDialog>(find.byType(DatePickerDialog));
  expect(d.lastDate, day);
  expect(d.initialDate, day);
  expect(d.currentDate, day);
  await t.tap(find.text('OK'));
  await _settle(t);
}

/// Opens the date picker from [open] and checks its cap, today, the date it
/// shows and, when given, its first day; then confirms it.
Future<void> _cap(WidgetTester t, Finder open,
    {required DateTime cap, required DateTime today, DateTime? shown, DateTime? first}) async {
  await t.ensureVisible(open);
  await t.tap(open);
  await _settle(t);
  expect(t.takeException(), isNull);
  final d = t.widget<DatePickerDialog>(find.byType(DatePickerDialog));
  expect(d.lastDate, cap);
  expect(d.currentDate, today);
  if (shown != null) expect(d.initialDate, shown);
  if (first != null) expect(d.firstDate, first);
  await t.tap(find.text('OK'));
  await _settle(t);
}

Finder _round(String label) => find.descendant(
    of: find.byWidgetPredicate((w) => w is Semantics && w.properties.label == label),
    matching: find.byType(BlTap));

Widget _opener() => Scaffold(
    body: Builder(
        builder: (c) => TextButton(
            onPressed: () => Navigator.push(
                c, MaterialPageRoute(builder: (_) => const DayBookScreen())),
            child: const Text('open'))));

extension on WidgetTester {
  Future<void> pageBack_() async {
    Navigator.of(element(find.byType(DayBookScreen))).pop();
    await _settle(this);
  }
}

Widget _salesReturn(DateTime billed) => SalesReturnFormScreen(
    invoice: Invoice(
        id: 'SAL-S1', clientId: 'C1', clientName: 'Test Client',
        invoiceDate: _iso(billed), grandTotal: 500, paidAmount: 500,
        paymentMethod: 'CASH', saleId: 'SAL-S1',
        items: const [
          {'id': 'P1', 'name': 'Rice 5kg', 'quantity': 1, 'rate': 500, 'taxRate': 0}
        ]));

List<Override> _salesOverrides(_Refunds api) => [
      refundsApiProvider.overrideWithValue(api),
      syncServiceProvider.overrideWithValue(_Sync()),
      tenantProfileProvider.overrideWith((ref) async => null),
      recentSalesProvider.overrideWith((ref) async => []),
      invoicesProvider.overrideWith((ref) async => []),
      clientsProvider.overrideWith((ref) async => []),
    ];

Widget _purchaseReturn(DateTime billed) => PurchaseReturnFormScreen(
        purchase: Purchase.fromMap({
      'id': 'PUR-1', 'supplier_name': 'Supplier', 'total_amount': 100,
      'quantity': 2, 'date': _iso(billed), 'linked_product_id': 'P1',
    }));

List<Override> _statementOverrides(Client client, DateTime day) => [
      refundsApiProvider.overrideWithValue(_Refunds()),
      syncServiceProvider.overrideWithValue(_Sync()),
      clientsProvider.overrideWith((ref) async => [client]),
      invoicesProvider.overrideWith((ref) async => []),
      recentSalesProvider.overrideWith((ref) async => [
            Sale(
                id: 'SAL-S1', shopId: 'C1', paymentMethod: 'CASH',
                totalAmount: 2450, paidAmount: 2450, date: _iso(day))
          ]),
      clientPaymentsForClientProvider.overrideWith((ref, id) async => []),
      saleReceiptsForClientProvider.overrideWith((ref, id) async => []),
      productsProvider.overrideWith((ref) async => []),
      businessProfileProvider.overrideWith((ref) async => null),
    ];

void main() {
  tearDown(() => phoneNow = DateTime.now);

  for (final (name, instant, day) in _instants) {
    group(name, () {
      setUp(() => phoneNow = () => instant.toLocal());

      testWidgets('Day Book opens on the shop day, with no next day', (t) async {
        final repo = _DayBook();
        await _pump(t, const DayBookScreen(), [daybookRepositoryProvider.overrideWithValue(repo)]);
        expect(repo.asked, [_iso(day)]);
        expect(find.text(dayBookDateLabel(_iso(day))), findsOneWidget);
        Finder round(String label) => find.descendant(
            of: find.byWidgetPredicate((w) => w is Semantics && w.properties.label == label),
            matching: find.byType(BlTap));
        BlTap next() => t.widget<BlTap>(round('Next day'));
        expect(next().onTap, isNull);
        await _picker(t, find.text(dayBookDateLabel(_iso(day))), day);
        // A day back, Next day works, and it stops at the shop day again.
        await t.tap(round('Previous day'));
        await _settle(t);
        next().onTap!();
        await _settle(t);
        expect(find.text(dayBookDateLabel(_iso(day))), findsOneWidget);
        expect(next().onTap, isNull);
      });

      testWidgets('sales return is dated and capped by the shop day', (t) async {
        final api = _Refunds();
        await _pump(
            t,
            SalesReturnFormScreen(
                invoice: Invoice(
                    id: 'SAL-S1', clientId: 'C1', clientName: 'Test Client',
                    invoiceDate: _iso(day), grandTotal: 500, paidAmount: 500,
                    paymentMethod: 'CASH', saleId: 'SAL-S1',
                    items: const [
                      {'id': 'P1', 'name': 'Rice 5kg', 'quantity': 1, 'rate': 500, 'taxRate': 0}
                    ])),
            [
              refundsApiProvider.overrideWithValue(api),
              syncServiceProvider.overrideWithValue(_Sync()),
              tenantProfileProvider.overrideWith((ref) async => null),
              recentSalesProvider.overrideWith((ref) async => []),
              invoicesProvider.overrideWith((ref) async => []),
              clientsProvider.overrideWith((ref) async => []),
            ]);
        await t.tap(find.text('Rice 5kg'));
        await _settle(t);
        await _picker(t, find.textContaining('Mar ${day.year}').last, day);
        t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed();
        await _settle(t);
        expect(api.dates, [_iso(day)]);
      });

      testWidgets('purchase return is dated and capped by the shop day', (t) async {
        final repo = _Returns();
        await _pump(
            t,
            PurchaseReturnFormScreen(
                purchase: Purchase.fromMap({
              'id': 'PUR-1', 'supplier_name': 'Supplier', 'total_amount': 100,
              'quantity': 2, 'date': _iso(day), 'linked_product_id': 'P1',
            })),
            [returnsRepositoryProvider.overrideWithValue(repo)]);
        await _picker(t, find.textContaining('Mar ${day.year}').last, day);
        await t.enterText(find.byType(TextField).first, '1');
        await _settle(t);
        t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed();
        await _settle(t);
        expect(repo.dates, [_iso(day)]);
      });

      testWidgets('pay-back is dated and capped by the shop day', (t) async {
        final api = _Refunds();
        final client = Client(id: 'C1', name: 'Test Client', outstandingBalance: -500);
        await _pump(
            t,
            Scaffold(
                body: Builder(
                    builder: (c) => TextButton(
                        onPressed: () => showPayBackSheet(c, client), child: const Text('open')))),
            [
              refundsApiProvider.overrideWithValue(api),
              clientsProvider.overrideWith((ref) async => [client]),
              recentSalesProvider.overrideWith((ref) async => []),
              invoicesProvider.overrideWith((ref) async => []),
            ]);
        await t.tap(find.text('open'));
        await _settle(t);
        await _picker(t, find.textContaining('Mar ${day.year}').last, day);
        await t.drag(find.byKey(const ValueKey('pay-back-slide')), const Offset(500, 0));
        await _settle(t);
        expect(api.dates, [_iso(day)]);
        expect(find.textContaining('cash book today.'), findsOneWidget);
      });

      testWidgets('client statement runs up to the shop day', (t) async {
        final client = Client(id: 'C1', name: 'Test Client', outstandingBalance: 0);
        await _pump(t, ClientStatementSheet(client: client), [
          refundsApiProvider.overrideWithValue(_Refunds()),
          syncServiceProvider.overrideWithValue(_Sync()),
          clientsProvider.overrideWith((ref) async => [client]),
          invoicesProvider.overrideWith((ref) async => []),
          recentSalesProvider.overrideWith((ref) async => [
                Sale(
                    id: 'SAL-S1', shopId: 'C1', paymentMethod: 'CASH',
                    totalAmount: 2450, paidAmount: 2450, date: _iso(day))
              ]),
          clientPaymentsForClientProvider.overrideWith((ref, id) async => []),
          saleReceiptsForClientProvider.overrideWith((ref, id) async => []),
          productsProvider.overrideWith((ref) async => []),
          businessProfileProvider.overrideWith((ref) async => null),
        ]);
        // A bill made today is in the range the screen opens on.
        expect(find.textContaining('2,450'), findsWidgets);
        await t.tap(find.text('Custom'));
        await _settle(t);
        expect(t.takeException(), isNull);
        final d = t.widget<DateRangePickerDialog>(find.byType(DateRangePickerDialog));
        expect(d.lastDate, day);
        expect(d.initialDateRange!.end, day);
      });

      testWidgets('Day Book: a day ahead of the shop day, from History, still opens the picker',
          (t) async {
        final ahead = DateTime(day.year, day.month, day.day + 2);
        final repo = _DayBook()
          ..records = [
            DayBookRecord(
                id: 'D1', tenantId: 'T1', date: _iso(ahead), openingBalance: 0,
                closingBalance: 0, totalSales: 0, totalExpenses: 0, isClosed: false)
          ];
        await _pump(t, const DayBookScreen(), [daybookRepositoryProvider.overrideWithValue(repo)]);
        await t.tap(find.bySemanticsLabel('Day Book history'));
        await _settle(t);
        await t.tap(find.bySemanticsLabel(RegExp(r'\. Open$')));
        await _settle(t);
        await _cap(t, find.text(dayBookDateLabel(_iso(ahead))), cap: ahead, today: day);
        expect(repo.asked.last, _iso(ahead));
      });

      testWidgets('Day Book left and reopened next morning is on the new shop day', (t) async {
        final repo = _DayBook();
        await _pump(t, _opener(), [daybookRepositoryProvider.overrideWithValue(repo)]);
        final next = DateTime(day.year, day.month, day.day + 1);
        Future<void> reopen() async {
          await t.pageBack_();
          await t.tap(find.text('open'));
          await _settle(t);
        }

        await t.tap(find.text('open'));
        await _settle(t);
        // Away from today and back to it: still "today", not that date.
        await t.tap(_round('Previous day'));
        await _settle(t);
        await t.tap(_round('Next day'));
        await _settle(t);
        phoneNow = () => instant.add(const Duration(days: 1)).toLocal();
        await reopen();
        expect(find.text(dayBookDateLabel(_iso(next))), findsOneWidget);
        expect(repo.asked.last, _iso(next));

        // A day picked in the past stays picked.
        await t.tap(_round('Previous day'));
        await _settle(t);
        phoneNow = () => instant.add(const Duration(days: 2)).toLocal();
        await reopen();
        expect(find.text(dayBookDateLabel(_iso(day))), findsOneWidget);
      });

      testWidgets('Day Book: an open screen keeps its day; today picked in History moves on',
          (t) async {
        final repo = _DayBook()
          ..records = [
            DayBookRecord(
                id: 'D1', tenantId: 'T1', date: _iso(day), openingBalance: 0,
                closingBalance: 0, totalSales: 0, totalExpenses: 0, isClosed: false)
          ];
        await _pump(t, _opener(), [daybookRepositoryProvider.overrideWithValue(repo)]);
        await t.tap(find.text('open'));
        await _settle(t);
        await t.tap(find.bySemanticsLabel('Day Book history'));
        await _settle(t);
        await t.tap(find.bySemanticsLabel(RegExp(r'\. Open$')));
        await _settle(t);
        // Midnight passes with the screen open: typing redraws it, same day.
        phoneNow = () => instant.add(const Duration(days: 1)).toLocal();
        await t.enterText(find.byType(TextField).first, '5');
        await _settle(t);
        expect(find.text(dayBookDateLabel(_iso(day))), findsOneWidget);
        await t.pageBack_();
        await t.tap(find.text('open'));
        await _settle(t);
        final next = DateTime(day.year, day.month, day.day + 1);
        expect(find.text(dayBookDateLabel(_iso(next))), findsOneWidget);
      });

      for (final (from, offset) in [('before', -3), ('ahead of', 2)]) {
        final billed = DateTime(day.year, day.month, day.day + offset);
        final dated = offset > 0 ? billed : day;

        testWidgets('sales return of a bill dated $from the shop day', (t) async {
          final api = _Refunds();
          await _pump(t, _salesReturn(billed), _salesOverrides(api));
          await t.tap(find.text('Rice 5kg'));
          await _settle(t);
          await _cap(t, find.textContaining('Mar ${day.year}').last,
              cap: dated, today: day, shown: dated, first: billed);
          t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed();
          await _settle(t);
          expect(api.dates, [_iso(dated)]);
        });

        testWidgets('purchase return of a bill dated $from the shop day', (t) async {
          final repo = _Returns();
          await _pump(t, _purchaseReturn(billed),
              [returnsRepositoryProvider.overrideWithValue(repo)]);
          // The bill's own date is on the card above the return's.
          await _cap(t, find.textContaining('Mar ${day.year}').last,
              cap: dated, today: day, shown: dated, first: billed);
          await t.enterText(find.byType(TextField).first, '1');
          await _settle(t);
          t.widget<BlSlide>(find.byType(BlSlide)).onConfirmed();
          await _settle(t);
          expect(repo.dates, [_iso(dated)]);
        });
      }

      testWidgets('pay-back picker opens after the clock moves back', (t) async {
        final client = Client(id: 'C1', name: 'Test Client', outstandingBalance: -500);
        await _pump(
            t,
            Scaffold(
                body: Builder(
                    builder: (c) => TextButton(
                        onPressed: () => showPayBackSheet(c, client), child: const Text('open')))),
            [
              refundsApiProvider.overrideWithValue(_Refunds()),
              clientsProvider.overrideWith((ref) async => [client]),
              recentSalesProvider.overrideWith((ref) async => []),
              invoicesProvider.overrideWith((ref) async => []),
            ]);
        await t.tap(find.text('open'));
        await _settle(t);
        phoneNow = () => instant.subtract(const Duration(days: 1)).toLocal();
        await _cap(t, find.textContaining('Mar ${day.year}').last,
            cap: day, today: DateTime(day.year, day.month, day.day - 1));
      });

      testWidgets('statement range picker opens after the clock moves back', (t) async {
        final client = Client(id: 'C1', name: 'Test Client', outstandingBalance: 0);
        await _pump(t, ClientStatementSheet(client: client), _statementOverrides(client, day));
        phoneNow = () => instant.subtract(const Duration(days: 1)).toLocal();
        await t.tap(find.text('Custom'));
        await _settle(t);
        expect(t.takeException(), isNull);
        expect(t.widget<DateRangePickerDialog>(find.byType(DateRangePickerDialog)).lastDate, day);
      });

      testWidgets('report range picker opens after the clock moves back', (t) async {
        final range = DateTimeRange(start: DateTime(day.year, day.month, 1), end: day);
        await _pump(t, Scaffold(body: ReportRangeBar(range: range, onChanged: (_) {})), []);
        phoneNow = () => instant.subtract(const Duration(days: 1)).toLocal();
        await t.tap(find.bySemanticsLabel(RegExp('^Dates, ')));
        await _settle(t);
        expect(t.takeException(), isNull);
        expect(t.widget<DateRangePickerDialog>(find.byType(DateRangePickerDialog)).lastDate, day);
      });
    });
  }
}
