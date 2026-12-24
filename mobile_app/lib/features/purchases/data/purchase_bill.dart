/// One supplier bill: the purchase rows that share a bill_id.
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst.dart';
import 'package:mobile_app/features/purchases/data/purchase_gst_server.dart';

class PurchaseBillLine {
  final String id;
  final String? productId;
  final String productName;
  final double quantity;
  final double totalAmount;
  final String? notes;
  final double? taxRate;
  final double? productTaxRate;
  final bool hasGst;

  /// The bill's round-off when this line carries it (20270163), else 0.
  /// Inside [totalAmount].
  final double roundOff;

  const PurchaseBillLine({
    required this.id,
    this.productId,
    this.productName = 'Item',
    this.quantity = 0,
    this.totalAmount = 0,
    this.notes,
    this.taxRate,
    this.productTaxRate,
    this.hasGst = false,
    this.roundOff = 0,
  });

  double get unitPrice => quantity > 0 ? totalAmount / quantity : 0;
}

class PurchaseBill {
  final String billId;
  final String? supplierId;
  final String? supplierName;
  final String? supplierGstin;
  final String? billNo;
  final String? date;
  final String? paymentType;
  final List<PurchaseBillLine> lines;

  const PurchaseBill({
    required this.billId,
    this.supplierId,
    this.supplierName,
    this.supplierGstin,
    this.billNo,
    this.date,
    this.paymentType,
    this.lines = const [],
  });

  bool get anyWithoutGst => lines.any((l) => !l.hasGst);
  double get total => r2(lines.fold(0.0, (s, l) => s + l.totalAmount));

  /// Built from purchase rows (one bill), product rows and the supplier row.
  factory PurchaseBill.fromRows(
    String billId,
    List<Map<String, dynamic>> rows, {
    Map<String, Map<String, dynamic>> products = const {},
    Map<String, dynamic>? supplier,
  }) {
    double d(Object? v) => v is num ? v.toDouble() : double.tryParse('${v ?? ''}') ?? 0;
    final first = rows.isEmpty ? const <String, dynamic>{} : rows.first;
    return PurchaseBill(
      billId: billId,
      supplierId: first['supplier_id'] as String?,
      supplierName: first['supplier_name'] as String?,
      supplierGstin: supplier?['gstin'] as String?,
      billNo: first['bill_no'] as String?,
      date: first['date'] as String?,
      paymentType: first['payment_type'] as String?,
      lines: [
        for (final r in rows)
          PurchaseBillLine(
            id: r['id'] as String,
            productId: r['linked_product_id'] as String?,
            productName:
                (products[r['linked_product_id']]?['name'] ?? 'Item').toString(),
            quantity: d(r['quantity']),
            totalAmount: d(r['total_amount']),
            notes: r['notes'] as String?,
            taxRate: lineRate(r['tax_rate']),
            productTaxRate: productRate(products[r['linked_product_id']]),
            hasGst: rowHasGst(r),
            roundOff: d(r['round_off']),
          ),
      ],
    );
  }
}

/// The lines of the bill [billId] (a purchase's bill_id, or its own id for
/// an older row without one). Online only: a bill is edited against the
/// server's copy.
final purchaseBillProvider =
    FutureProvider.autoDispose.family<PurchaseBill, String>((ref, billId) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  final tenantId = ctx?.tenantId;
  if (tenantId == null) throw StateError('No shop for this sign-in');
  // Which columns exist depends on the server: ask first.
  await ref.watch(purchaseGstServerProvider.future);
  // round_off exists only once the server has 20270163.
  final cols =
      'id, bill_id, bill_no, supplier_id, supplier_name, linked_product_id, quantity, total_amount, '
      'notes, date, payment_type, created_at, tax_rate, cgst_amount, sgst_amount, igst_amount'
      '${PurchaseGstPayload.serverReady == true ? ', round_off' : ''}';
  var rows = await supabase
      .from('purchases')
      .select(cols)
      .eq('tenant_id', tenantId)
      .eq('bill_id', billId)
      .isFilter('deleted_at', null)
      .order('created_at');
  if ((rows as List).isEmpty) {
    rows = await supabase
        .from('purchases')
        .select(cols)
        .eq('tenant_id', tenantId)
        .eq('id', billId)
        .isFilter('deleted_at', null);
  }
  final list = (rows as List).map((e) => Map<String, dynamic>.from(e as Map)).toList();
  final pids = {for (final r in list) if (r['linked_product_id'] != null) r['linked_product_id'] as String};
  final products = <String, Map<String, dynamic>>{};
  if (pids.isNotEmpty) {
    final ps = await supabase
        .from('products')
        .select('id, name, taxRate')
        .eq('tenant_id', tenantId)
        .inFilter('id', pids.toList());
    for (final p in ps as List) {
      final m = Map<String, dynamic>.from(p as Map);
      products[m['id'] as String] = m;
    }
  }
  Map<String, dynamic>? supplier;
  final sid = list.isEmpty ? null : list.first['supplier_id'] as String?;
  if (sid != null) {
    final s = await supabase
        .from('suppliers')
        .select('id, gstin')
        .eq('tenant_id', tenantId)
        .eq('id', sid)
        .maybeSingle();
    supplier = s == null ? null : Map<String, dynamic>.from(s);
  }
  return PurchaseBill.fromRows(billId, list, products: products, supplier: supplier);
});

/// The edit_purchase_bill parameters that add GST to [bill]. Every line of
/// the bill is sent (the server refuses a partial bill). Only lines without
/// GST are taxed; a line that already has GST, or has no rate, sends no tax
/// keys and keeps its saved tax, price choice and round-off.
Map<String, dynamic> addGstBillParams({
  required String tenantId,
  required PurchaseBill bill,
  required List<double?> rates,
  required bool inclusive,
  required PurchaseGstShop shop,
  String? userId,
  PurchaseTotalRule? rule,
}) {
  return {
    'p_tenant_id': tenantId,
    'p_bill_id': bill.billId,
    'p_supplier_id': bill.supplierId,
    'p_payment_type': bill.paymentType,
    'p_date': bill.date,
    'p_bill_no': bill.billNo,
    'p_user_id': userId,
    'p_lines': [
      for (var i = 0; i < bill.lines.length; i++)
        {
          'id': bill.lines[i].id,
          'product_id': bill.lines[i].productId,
          'quantity': bill.lines[i].quantity,
          'notes': bill.lines[i].notes,
          ...PurchaseGstPayload.editLineMoney(
            typedAmount: bill.lines[i].totalAmount,
            savedRoundOff: bill.lines[i].roundOff,
            alreadyHasGst: bill.lines[i].hasGst,
            rule: rule,
            tax: computePurchaseLineTax(
                amount: r2(bill.lines[i].totalAmount - bill.lines[i].roundOff),
                rate: rates[i],
                inclusive: inclusive,
                shop: shop,
                supplierGstin: bill.supplierGstin),
          ),
        },
    ],
  };
}

/// Board 12: the bills in a month with a line that has no GST recorded.
class NoGstBill {
  final String billKey;
  final String firstLineId;
  final String? supplierName;
  final String? billNo;
  final String? date;
  final double total;
  const NoGstBill(this.billKey, this.firstLineId, this.supplierName, this.billNo,
      this.date, this.total);
}

/// [rows] are purchase rows (id, bill_id, bill_no, supplier_name, date,
/// total_amount, status and the tax columns, or a ready has_gst flag). A bill is listed when any of
/// its lines has no GST; its total is the whole bill.
List<NoGstBill> billsWithoutGst(List<Map<String, dynamic>> rows,
    {required int year, required int month}) {
  final prefix = '$year-${month.toString().padLeft(2, '0')}';
  final groups = <String, List<Map<String, dynamic>>>{};
  for (final r in rows) {
    if ((r['status'] ?? '').toString().toUpperCase() == 'CANCELLED') continue;
    final date = (r['date'] ?? '').toString();
    if (!date.startsWith(prefix)) continue;
    final key = (r['bill_id'] ?? r['id']).toString();
    (groups[key] ??= []).add(r);
  }
  final out = <NoGstBill>[];
  groups.forEach((key, lines) {
    if (lines.every((l) => (l['has_gst'] as bool?) ?? rowHasGst(l))) return;
    final first = lines.first;
    final noBill = (first['bill_no'] ?? '').toString().trim();
    out.add(NoGstBill(
      key,
      first['id'] as String,
      first['supplier_name'] as String?,
      noBill.isEmpty ? null : noBill,
      first['date'] as String?,
      r2(lines.fold(0.0, (s, l) => s + ((l['total_amount'] as num?)?.toDouble() ?? 0))),
    ));
  });
  out.sort((a, b) => (b.date ?? '').compareTo(a.date ?? ''));
  return out;
}
