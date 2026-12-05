// Money paid to a supplier after the bill (or on account) is cash out on the
// day it was paid. The phone Day Book never read supplier_payments, so its
// cash out and closing balance were short on those days while the web Day
// Book counted them.
import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/daybook/data/daybook_models.dart';
import 'package:mobile_app/features/daybook/data/daybook_repository.dart';

import 'support/fake_postgrest.dart';

const _day = '2026-11-16';

Map<String, dynamic> _pay(String id, num amount, String? method,
        {String tenant = 'T1', String date = _day, String? purchaseId,
        String? deletedAt, String? name = 'Supplier A'}) =>
    {
      'id': id, 'tenant_id': tenant, 'date': date, 'amount': amount,
      'payment_method': method, 'purchase_id': purchaseId,
      'supplier_name': name, 'deleted_at': deletedAt,
      'created_at': '${date}T10:00:00Z',
    };

void main() {
  test('supplier payments of the day are cash out, by how they were paid',
      () async {
    final server = FakePostgrest({
      'supplier_payments': [
        _pay('SP-CASH', 500, 'CASH', purchaseId: 'PUR-1'),
        _pay('SP-NULL', 100, null, name: null),
        _pay('SP-UPI', 250, 'UPI'),
        _pay('SP-OTHERDAY', 999, 'CASH', date: '2026-11-15'),
        _pay('SP-OTHERSHOP', 999, 'CASH', tenant: 'T2'),
        _pay('SP-DELETED', 999, 'CASH', deletedAt: '2026-11-16T11:00:00Z'),
      ],
      'purchases': [
        {
          'id': 'PUR-CR', 'tenant_id': 'T1', 'date': _day, 'deleted_at': null,
          'total_amount': 800, 'paid_amount': 0, 'payment_type': 'CREDIT',
          'created_at': '${_day}T09:00:00Z',
        },
      ],
    });
    final ledger = await DaybookRepository(server.client)
        .buildLedger(tenantId: 'T1', date: _day, dayBookList: const []);

    expect(ledger.fromCache, isFalse);
    expect(ledger.cashSupPay, 600);
    expect(ledger.bankSupPay, 250);
    expect(ledger.cashPurchPaid, 0);
    expect(ledger.cashOut, 600);
    expect(ledger.closingBal, -600);
    expect(ledger.totalPurchPaid, 850);

    final rows = ledger.entries.where((e) => e.id.startsWith('SP-')).toList();
    expect(rows.map((e) => e.id), unorderedEquals(['SP-CASH', 'SP-NULL', 'SP-UPI']));
    final cash = rows.firstWhere((e) => e.id == 'SP-CASH');
    expect(cash.type, EntryType.expense);
    expect(cash.title, 'Supplier — Supplier A');
    expect(cash.note, 'Order settlement');
    expect(cash.method, MethodKind.cash);
    final onAccount = rows.firstWhere((e) => e.id == 'SP-NULL');
    expect(onAccount.title, 'Supplier Payment');
    expect(onAccount.note, 'On-account');
    expect(onAccount.method, MethodKind.cash);
  });
}
