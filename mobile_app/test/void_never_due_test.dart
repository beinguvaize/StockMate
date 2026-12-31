// A voided bill is never due and never collectable, whichever of its fields
// says it is voided; and a part-paid bill still on this phone is not shown as
// paid. Made-up figures.
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/core/database/database.dart' show AppDatabase;
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:mobile_app/core/database/unsynced_sales.dart';
import 'package:mobile_app/features/clients_suppliers/data/party_aging.dart';
import 'package:mobile_app/features/clients_suppliers/data/statement_live.dart';
import 'package:mobile_app/features/clients_suppliers/presentation/client_settlement_screen.dart';
import 'package:mobile_app/features/daybook/data/day_book_rules.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/sales_view.dart';
import 'package:drift/native.dart';

import 'support/fake_sync_transport.dart' show saleParams;

Map<String, dynamic> bill(Map<String, dynamic> over) => {
      'id': 'SAL-1',
      'shopId': 'C1',
      'paymentMethod': 'UPI',
      'paymentStatus': 'PENDING',
      'status': 'COMPLETED',
      'totalAmount': 500,
      'paidAmount': 0,
      'date': '2026-12-20',
      ...over,
    };

Invoice invoice({String? status}) => Invoice.fromJson({
      'id': 'INV-SAL-1', 'sale_id': 'SAL-1', 'client_id': 'C1', 'grand_total': 500,
      'payment_status': 'UNPAID', 'status': status,
    });

void main() {
  for (final (what, over) in <(String, Map<String, dynamic>)>[
    ('voided_at, payment status PENDING', {'voided_at': '2026-12-20T10:00:00Z'}),
    ('voided_at, part paid', {'voided_at': '2026-12-20T10:00:00Z', 'paymentStatus': 'PARTIAL', 'paidAmount': 100}),
    ('status alone', {'status': 'VOIDED'}),
    ('payment status alone', {'paymentStatus': 'VOIDED'}),
  ]) {
    test('$what: not due, not collectable, nowhere', () {
      final row = bill(over);
      final s = Sale.fromJson(row);
      expect(saleOwes(s), isFalse);
      expect(unpaidBillsOf('C1', const [], [s]), isEmpty);
      expect(unpaidBillsOf('C1', [invoice()], [s]), isEmpty, reason: 'its invoice');
      expect(isLiveBill(s), isFalse);
      expect(clientAging([s], DateTime(2026, 12, 31)), isEmpty);
      expect(Invoice.fromSale(s).isVoided, isTrue);
      expect(isVoidedBill(row), isTrue);
    });
  }

  test('a cancelled invoice is not collectable, also when its bill is not loaded', () {
    expect(unpaidBillsOf('C1', [invoice(status: 'CANCELLED')], const []), isEmpty);
  });

  test('a live bill is due and collectable as before', () {
    final s = Sale.fromJson(bill({}));
    expect(saleOwes(s), isTrue);
    expect(unpaidBillsOf('C1', const [], [s]).single.id, 'SALE:SAL-1');
    expect(unpaidBillsOf('C1', [invoice()], [s]).single.id, 'INV-SAL-1');
    expect(isVoidedBill(bill({})), isFalse);
    final credit = Sale.fromJson(bill({'paymentMethod': 'CREDIT', 'paymentStatus': 'UNPAID'}));
    expect(unpaidBillsOf('C1', const [], [credit]), isEmpty, reason: 'it comes as its invoice');
    expect(unpaidBillsOf('C1', [invoice(status: 'CANCELLED')], [credit]).single.id, 'SALE:SAL-1');
  });

  group('a cash bill still on this phone', () {
    Future<Sale> waiting(num? paid, {String state = 'PENDING'}) async {
      final db = AppDatabase.connect(NativeDatabase.memory());
      final svc = SyncService(db, autoStart: false);
      final id = await svc.queueMutation(
          targetTable: 'rpc:process_sale', action: 'rpc', rpcName: 'process_sale',
          payload: {...saleParams('SAL-9', total: 114.7487), 'p_paid_amount': ?paid},
          fireAndForgetFlush: false);
      if (state != 'PENDING') {
        await db.customStatement("UPDATE sync_mutations SET status = '$state' WHERE id = $id");
      }
      final row = overlayUnsyncedSales(const [], await unsyncedOps(db, 'T1', includeSynced: true)).single;
      await db.close();
      return Sale.fromJson(row);
    }

    for (final (paid, status, due) in <(num?, String, String)>[
      (null, 'PAID', '0.00'),
      (40, 'PARTIAL', '74.75'),
      (0, 'UNPAID', '114.75'),
      (114.75, 'PAID', '0.00'),
      (500, 'PAID', '0.00'),
    ]) {
      test('$paid taken on 114.75: $status, as the server will make it', () async {
        final s = await waiting(paid);
        expect((s.paymentStatus, saleDue(s).toStringAsFixed(2)), (status, due));
        final sent = await waiting(paid, state: 'SUCCESS');
        expect(sent.paymentStatus, status, reason: 'sent, not read back yet');
      });
    }

    test('one the server refused is not turned into money owed', () async {
      expect((await waiting(40, state: 'FAILED')).paymentStatus, 'PAID');
    });
  });
}
