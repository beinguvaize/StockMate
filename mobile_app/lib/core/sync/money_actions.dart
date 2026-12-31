// Corrections that need the server right now: deleting a bill, deleting a
// client, editing or deleting a supplier payment.
//
// None of these is ever queued. Each one is a single call to a server
// function (or one soft-delete UPDATE) that reverses stock, money and the
// books in one transaction; the phone computes nothing and writes nothing
// else. A queued delete replayed hours later would land on a bill or a
// balance the person never saw, so offline the action says it needs the
// internet instead.
//
// How a failure is told (sync_errors.dart decides which kind it is):
//   refused   the server answered no: its own reason, as it gave it
//   never     the request provably never left the phone: nothing changed
//   unclear   anything else (timeout, dropped reply, 5xx): it may have
//             committed. "May have gone through. Check ... before trying
//             again." Never "Not saved".

import 'package:mobile_app/core/update/distribution.dart';
import 'package:mobile_app/features/reports/data/read_all_rows.dart';
import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show PostgrestException, AuthException, CountOption;

/// Said when a write's outcome is not known.
String mayHaveGoneThrough([String where = 'the statement']) =>
    'May have gone through. Check $where before trying again.';

const kNeedsInternetDelete = 'Deleting a bill needs the internet.';

/// The server's sentence, without a machine marker in front
/// ("EDIT_SUPPLIER_PAYMENT_OVER_BILL: 900 is more than ..." -> "900 is ...").
String serverReason(Object e) {
  var msg = e is PostgrestException
      ? e.message
      : e is AuthException
          ? e.message
          : e.toString();
  // Before the marker is cut: it is what marks a plan refusal.
  msg = withoutUpgradeAsk(msg).replaceFirst(RegExp(r'^[A-Z][A-Z0-9_]{3,}:\s*'), '').trim();
  return msg.isEmpty ? 'No reason was given.' : msg;
}

/// The server's refusal code (20270105: sent in the error's HINT), or null.
String? refusalCode(Object e) {
  if (e is! PostgrestException) return null;
  final h = (e.hint ?? '').toString().trim();
  return RegExp(r'^[A-Z][A-Z0-9_]+$').hasMatch(h) ? h : null;
}

/// The server does not have this function (an older server).
bool isMissingFunction(Object e) =>
    e is PostgrestException &&
    (e.code == 'PGRST202' || e.code == '42883');

/// delete_supplier_payment's refusal for a payment that is not there
/// ("Payment X not found, or already deleted"): after an unclear first try,
/// it means that try landed.
bool isAlreadyDeletedRefusal(Object e) =>
    e is PostgrestException &&
    classifyFailure(e) == FailureKind.refused &&
    e.message.contains('already deleted');

/// The server does not have this column (an older server).
bool isMissingColumn(Object e) =>
    e is PostgrestException &&
    (e.code == '42703' || e.code == 'PGRST204');

/// What the person is told when a correction fails. [where] names the place
/// to check when it may have gone through.
String writeFailureText(Object e, {String where = 'the statement'}) {
  // A plain sentence thrown on purpose (no shop, not signed in).
  if (e is String) return e;
  final kind = classifyFailure(e);
  if (kind == FailureKind.refused) return serverReason(e);
  if (kind == FailureKind.auth) {
    return 'Sign in again, then try once more. Nothing was changed. (${serverReason(e)})';
  }
  if (requestNeverLeft(e)) {
    return 'Could not reach the server, so nothing was changed. Check your '
        'internet and try again.';
  }
  return mayHaveGoneThrough(where);
}

/// True when [e] means the outcome is unknown (so the screen re-reads).
bool isUnclearFailure(Object e) =>
    e is! String &&
    classifyFailure(e) == FailureKind.transport &&
    !requestNeverLeft(e);

/// The server calls behind the corrections. Tests hand in a fake.
abstract class MoneyActionsApi {
  Future<bool> isOnline();

  /// The sale as the server has it now (every column), or null.
  Future<Map<String, dynamic>?> saleRow(String tenantId, String saleId);

  /// Live returns booked against the sale.
  Future<int> saleReturnCount(String tenantId, String saleId);

  /// The live invoices of the sale (id, invoice_number, irn, irn_status).
  Future<List<Map<String, dynamic>>> saleInvoices(String tenantId, String saleId);

  /// clients.outstanding_balance now: owed (+) or advance (-). Null if the
  /// client is not there.
  Future<double?> clientBalance(String tenantId, String clientId);

  /// delete_sale: voids the bill (stock back, its money entries removed,
  /// receipts re-spread) and hides it and its invoice.
  Future<void> deleteSale(String tenantId, String saleId);

  /// The same soft delete the web's Clients page does.
  Future<void> deleteClient(String tenantId, String clientId);

  /// Live supplier_payments of one supplier, newest first.
  Future<List<Map<String, dynamic>>> supplierPayments(
      String tenantId, String supplierId);

  /// delete_supplier_payment. Answers the total removed.
  Future<double> deleteSupplierPayment(String tenantId, String paymentId);

  /// The purchase line and, when it is part of a bill, every live line of
  /// that bill. Throws a missing-column error on an older server.
  Future<List<Map<String, dynamic>>> purchaseBillLines(
      String tenantId, String purchaseId);

  /// Live purchase returns against these lines.
  Future<int> purchaseReturnCount(String tenantId, List<String> lineIds);

  /// Live supplier payments against these lines other than the bill's own
  /// `<line>-PAY` / `<line>-REST` rows (those go with the bill).
  Future<({int count, double sum})> purchaseLaterPayments(
      String tenantId, List<String> lineIds);

  /// What the shop owes the supplier now, worked out from the bills the way
  /// the Suppliers list does (bills owed less money paid on account).
  Future<double> supplierOwed(String tenantId, String supplierId);

  /// delete_purchase (server 20270136): stock and money. [wholeBill] true
  /// deletes every line of the bill [purchaseId] is on; false deletes that
  /// one line only (the web's one-line delete, PR 258).
  Future<Map<String, dynamic>> deletePurchase(String tenantId, String purchaseId,
      {bool wholeBill = true});

  /// Product names by id, for naming a bill's lines. Display only.
  Future<Map<String, String>> productNames(String tenantId, List<String> ids);

  /// How many live bills a client has and the date of the last one, for the
  /// delete-client sheet ("Bills kept"). Display only.
  Future<({int count, String? last})> clientBillsKept(
      String tenantId, String clientId);

  /// False on a server without delete_purchase (production before
  /// 20270105). Asks with an id no purchase has: the function refuses it
  /// ("not found") before writing anything; a missing function says so.
  Future<bool> deletePurchaseAvailable(String tenantId);

  /// settle_sale_payment: money received against one bill. [opId] names this
  /// one payment (`p_op_id`, server 20270104_settle_sale_payment_resend_guard):
  /// a resend under the same id writes nothing and answers `duplicate: true`.
  Future<Map<String, dynamic>?> settleSalePayment(String tenantId, String saleId,
      {required double amount,
      required String method,
      required String date,
      required String opId});

  /// edit_supplier_payment. Answers the payment's id afterwards.
  Future<String?> editSupplierPayment(
    String tenantId,
    String paymentId, {
    required double amount,
    required String method,
    required String date,
    required String? note,
    required String? referenceNo,
  });
}

class SupabaseMoneyActions implements MoneyActionsApi {
  static const _t = Duration(seconds: 15);

  @override
  Future<bool> isOnline() async =>
      (await Connectivity().checkConnectivity()) != ConnectivityResult.none;

  @override
  Future<Map<String, dynamic>?> saleRow(String tenantId, String saleId) async =>
      await supabase
          .from('sales')
          .select()
          .eq('tenant_id', tenantId)
          .eq('id', saleId)
          .maybeSingle()
          .timeout(_t);

  @override
  Future<int> saleReturnCount(String tenantId, String saleId) async {
    final rows = await supabase
        .from('sales_returns')
        .select('id')
        .eq('tenant_id', tenantId)
        .eq('sale_id', saleId)
        .isFilter('deleted_at', null)
        .limit(5)
        .timeout(_t);
    return (rows as List).length;
  }

  @override
  Future<List<Map<String, dynamic>>> saleInvoices(String tenantId, String saleId) async {
    final rows = await supabase
        .from('invoices')
        .select('id, invoice_number, irn, irn_status')
        .eq('tenant_id', tenantId)
        .eq('sale_id', saleId)
        .isFilter('deleted_at', null)
        .limit(10)
        .timeout(_t);
    return (rows as List).cast<Map<String, dynamic>>();
  }

  static const _lineCols = 'id, bill_id, supplier_id, supplier_name, total_amount, '
      'paid_amount, payment_type, quantity, linked_product_id, date, deleted_at';

  @override
  Future<List<Map<String, dynamic>>> purchaseBillLines(
      String tenantId, String purchaseId) async {
    final first = await supabase
        .from('purchases')
        .select(_lineCols)
        .eq('tenant_id', tenantId)
        .eq('id', purchaseId)
        .maybeSingle()
        .timeout(_t);
    if (first == null) return [];
    final bill = first['bill_id'];
    if (bill == null || first['deleted_at'] != null) return [first];
    final rows = await supabase
        .from('purchases')
        .select(_lineCols)
        .eq('tenant_id', tenantId)
        .eq('bill_id', bill)
        .isFilter('deleted_at', null)
        .timeout(_t);
    final l = (rows as List).cast<Map<String, dynamic>>();
    return l.isEmpty ? [first] : l;
  }

  @override
  Future<int> purchaseReturnCount(String tenantId, List<String> lineIds) async {
    final rows = await supabase
        .from('purchase_returns')
        .select('id')
        .eq('tenant_id', tenantId)
        .inFilter('purchase_id', lineIds)
        .isFilter('deleted_at', null)
        .limit(5)
        .timeout(_t);
    return (rows as List).length;
  }

  @override
  Future<({int count, double sum})> purchaseLaterPayments(
      String tenantId, List<String> lineIds) async {
    final rows = await supabase
        .from('supplier_payments')
        .select('id, amount, purchase_id')
        .eq('tenant_id', tenantId)
        .inFilter('purchase_id', lineIds)
        .isFilter('deleted_at', null)
        .timeout(_t);
    var n = 0;
    var sum = 0.0;
    for (final r in (rows as List).cast<Map<String, dynamic>>()) {
      final id = '${r['id']}', line = '${r['purchase_id']}';
      if (id == '$line-PAY' || id.startsWith('$line-REST')) continue;
      n++;
      sum += (r['amount'] as num?)?.toDouble() ?? 0;
    }
    return (count: n, sum: sum);
  }

  @override
  Future<double> supplierOwed(String tenantId, String supplierId) async {
    final bills = await readAllRows(
        'purchases',
        (from, to) => supabase
            .from('purchases')
            .select('total_amount, paid_amount')
            .eq('tenant_id', tenantId)
            .eq('supplier_id', supplierId)
            .isFilter('deleted_at', null)
            .order('id')
            .range(from, to)
            .timeout(_t));
    var owed = 0.0;
    for (final r in bills) {
      final d = ((r['total_amount'] as num?)?.toDouble() ?? 0) -
          ((r['paid_amount'] as num?)?.toDouble() ?? 0);
      if (d > 0) owed += d;
    }
    final adv = await readAllRows(
        'supplier payments',
        (from, to) => supabase
            .from('supplier_payments')
            .select('amount')
            .eq('tenant_id', tenantId)
            .eq('supplier_id', supplierId)
            .isFilter('deleted_at', null)
            .isFilter('purchase_id', null)
            .order('id')
            .range(from, to)
            .timeout(_t));
    for (final r in adv) {
      owed -= (r['amount'] as num?)?.toDouble() ?? 0;
    }
    return owed;
  }

  @override
  Future<bool> deletePurchaseAvailable(String tenantId) async {
    try {
      // Server 20270136 answers an id no purchase has with
      // {not_found: true} and writes nothing; any answer at all means the
      // function is there. (An earlier draft raised "not found": caught
      // below as a PostgrestException, also "there".)
      await supabase.rpc('delete_purchase', params: {
        'p_tenant_id': tenantId,
        'p_purchase_id': '__phone_probe__',
        'p_whole_bill': true,
      }).timeout(_t);
      return true;
    } catch (e) {
      if (isMissingFunction(e)) return false;
      if (e is PostgrestException) return true; // it answered: it exists
      rethrow; // transport: unknown
    }
  }

  @override
  Future<Map<String, dynamic>> deletePurchase(String tenantId, String purchaseId,
      {bool wholeBill = true}) async {
    final r = await supabase.rpc('delete_purchase', params: {
      'p_tenant_id': tenantId,
      'p_purchase_id': purchaseId,
      'p_whole_bill': wholeBill,
    }).timeout(_t);
    return r is Map ? Map<String, dynamic>.from(r) : <String, dynamic>{};
  }

  @override
  Future<Map<String, String>> productNames(
      String tenantId, List<String> ids) async {
    if (ids.isEmpty) return {};
    final rows = await supabase
        .from('products')
        .select('id, name')
        .eq('tenant_id', tenantId)
        .inFilter('id', ids)
        .timeout(_t);
    return {
      for (final r in (rows as List).cast<Map<String, dynamic>>())
        '${r['id']}': (r['name'] ?? '').toString(),
    };
  }

  @override
  Future<({int count, String? last})> clientBillsKept(
      String tenantId, String clientId) async {
    // The server counts: rows asked for stop at 1,000 an answer.
    final count = await supabase
        .from('sales')
        .count(CountOption.exact)
        .eq('tenant_id', tenantId)
        .eq('shopId', clientId)
        .isFilter('deleted_at', null)
        .timeout(_t);
    final newest = await supabase
        .from('sales')
        .select('date')
        .eq('tenant_id', tenantId)
        .eq('shopId', clientId)
        .isFilter('deleted_at', null)
        .order('date', ascending: false)
        .limit(1)
        .timeout(_t);
    return (count: count, last: newest.isEmpty ? null : newest.first['date']?.toString());
  }

  @override
  Future<Map<String, dynamic>?> settleSalePayment(String tenantId, String saleId,
      {required double amount,
      required String method,
      required String date,
      required String opId}) async {
    final r = await supabase.rpc('settle_sale_payment', params: {
      'p_sale_id': saleId,
      'p_amount': amount,
      'p_tenant_id': tenantId,
      'p_method': method,
      'p_date': date,
      'p_op_id': opId,
    }).timeout(_t);
    return r is Map ? Map<String, dynamic>.from(r) : null;
  }

  @override
  Future<double?> clientBalance(String tenantId, String clientId) async {
    final r = await supabase
        .from('clients')
        .select('outstanding_balance')
        .eq('tenant_id', tenantId)
        .eq('id', clientId)
        .isFilter('deleted_at', null)
        .maybeSingle()
        .timeout(_t);
    if (r == null) return null;
    return (r['outstanding_balance'] as num?)?.toDouble() ?? 0;
  }

  @override
  Future<void> deleteSale(String tenantId, String saleId) async {
    await supabase.rpc('delete_sale', params: {
      'p_id': saleId,
      'p_tenant_id': tenantId,
      'p_user_id': supabase.auth.currentUser?.id,
    }).timeout(_t);
  }

  @override
  Future<void> deleteClient(String tenantId, String clientId) async {
    // select('id') so a write that matched nothing (already gone, or not this
    // shop's) is refused, not reported as done.
    final rows = await supabase
        .from('clients')
        .update({'deleted_at': DateTime.now().toUtc().toIso8601String()})
        .eq('tenant_id', tenantId)
        .eq('id', clientId)
        .isFilter('deleted_at', null)
        .select('id')
        .timeout(_t);
    if ((rows as List).isEmpty) {
      throw const PostgrestException(
          message: 'This client was not found. It may already be deleted.',
          code: 'ZERO_ROWS');
    }
  }

  @override
  Future<List<Map<String, dynamic>>> supplierPayments(
      String tenantId, String supplierId) async {
    final rows = await supabase
        .from('supplier_payments')
        .select('id, supplier_id, amount, payment_method, reference_no, date, '
            'note, purchase_id, created_at')
        .eq('tenant_id', tenantId)
        .eq('supplier_id', supplierId)
        .isFilter('deleted_at', null)
        .order('date', ascending: false)
        .order('created_at', ascending: false)
        .limit(200)
        .timeout(_t);
    return (rows as List).cast<Map<String, dynamic>>();
  }

  @override
  Future<double> deleteSupplierPayment(String tenantId, String paymentId) async {
    final r = await supabase.rpc('delete_supplier_payment', params: {
      'p_tenant_id': tenantId,
      'p_payment_id': paymentId,
    }).timeout(_t);
    return (r as num?)?.toDouble() ?? 0;
  }

  @override
  Future<String?> editSupplierPayment(
    String tenantId,
    String paymentId, {
    required double amount,
    required String method,
    required String date,
    required String? note,
    required String? referenceNo,
  }) async {
    // Reference and note are both sent as they stand: the server keeps a
    // field only when it is passed as null, and the editor shows the note,
    // so an emptied note is '' (cleared), never null (kept).
    final r = await supabase.rpc('edit_supplier_payment', params: {
      'p_tenant_id': tenantId,
      'p_payment_id': paymentId,
      'p_amount': amount,
      'p_method': method,
      'p_date': date,
      'p_reference_no': referenceNo,
      'p_note': note ?? '',
    }).timeout(_t);
    return r?.toString();
  }
}

final moneyActionsProvider =
    Provider<MoneyActionsApi>((ref) => SupabaseMoneyActions());

/// Runs [call] online only. Offline: throws [needsInternet] as a plain
/// sentence and sends nothing.
Future<T> onlineOnly<T>(MoneyActionsApi api, String needsInternet,
    Future<T> Function() call) async {
  bool online;
  try {
    online = await api.isOnline();
  } catch (e) {
    debugPrint('[money] connectivity check failed: $e');
    online = true; // let the call itself say
  }
  if (!online) throw needsInternet;
  return call();
}
