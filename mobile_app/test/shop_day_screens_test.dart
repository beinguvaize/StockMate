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
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #fetchDayBookList) return Future.value(<DayBookRecord>[]);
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
    });
  }
}
