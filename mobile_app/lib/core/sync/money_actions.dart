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

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/database/sync_errors.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show PostgrestException, AuthException;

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
  msg = msg.replaceFirst(RegExp(r'^[A-Z][A-Z0-9_]{3,}:\s*'), '').trim();
  return msg.isEmpty ? 'No reason was given.' : msg;
}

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

  /// The live invoice made from the sale (id, invoice_number, irn), or null.
  Future<Map<String, dynamic>?> saleInvoice(String tenantId, String saleId);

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
  Future<Map<String, dynamic>?> saleInvoice(String tenantId, String saleId) async {
    final rows = await supabase
        .from('invoices')
        .select('id, invoice_number, irn, irn_status')
        .eq('tenant_id', tenantId)
        .eq('sale_id', saleId)
        .isFilter('deleted_at', null)
        .limit(1)
        .timeout(_t);
    final l = (rows as List).cast<Map<String, dynamic>>();
    return l.isEmpty ? null : l.first;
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
