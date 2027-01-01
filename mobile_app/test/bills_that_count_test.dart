// One table for the phone and the web: src/lib/billsThatCount.test.js reads the
// same file. Made-up figures.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mobile_app/features/invoices/data/models/invoice.dart';
import 'package:mobile_app/features/invoices/presentation/invoices_screen.dart';
import 'package:mobile_app/features/sales/data/models/sale.dart';
import 'package:mobile_app/features/sales/presentation/sales_view.dart';

void main() {
  final table = jsonDecode(File('../shared/fixtures/bills_that_count.json').readAsStringSync()) as Map<String, dynamic>;
  List<Map<String, dynamic>> rows(String k) => [for (final c in table[k] as List) c as Map<String, dynamic>];

  // A deleted bill never reaches the phone's lists: every read leaves it out.
  final bills = rows('bills').where((c) => (c['row'] as Map)['deleted_at'] == null).toList();
  Sale sale(Map<String, dynamic> c) => Sale.fromJson({'id': 'SAL-${c['what']}', 'date': '2026-12-20', ...c['row'] as Map<String, dynamic>});
  for (final c in bills) {
    test('bill, ${c['what']}: ${c['counts']}', () => expect(countsAsSale(sale(c)), c['counts']));
  }
  test('the total and the number of bills', () {
    final t = salesTotals([for (final c in bills) sale(c)], null);
    expect({'total': t.total, 'count': t.bills}, table['sales']);
  });

  Invoice invoice(Map<String, dynamic> c) =>
      Invoice.fromJson({'id': 'INV-${c['what']}', 'invoice_date': '2026-12-20', ...c['row'] as Map<String, dynamic>});
  const names = {
    InvoiceStatus.paid: 'PAID',
    InvoiceStatus.partial: 'PARTIAL',
    InvoiceStatus.overdue: 'OVERDUE',
    InvoiceStatus.pending: 'UNPAID',
    InvoiceStatus.cancelled: 'CANCELLED',
  };
  for (final c in rows('invoices')) {
    test('invoice, ${c['what']}: ${c['shows']}', () => expect(names[invoiceStatusOf(invoice(c))], c['shows']));
  }
  test('the figures over the invoices', () {
    final f = invoiceFigures([for (final c in rows('invoices')) invoice(c)], DateTime(2026, 12));
    final want = table['figures'] as Map<String, dynamic>;
    expect((f.outstanding, f.unpaid, f.overdue, f.collected),
        (want['outstanding'], want['unpaidCount'], 1, want['collected']));
    expect(invoiceFigures([invoice(rows('invoices').first)], DateTime(2027)).collected, 0, reason: 'an earlier month');
  });
}
