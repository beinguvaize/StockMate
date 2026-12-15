// The server calls behind cash return and refund (20270186..20270189).
//
// None of these is ever queued. A refund needs the server right now: the
// most that can go back depends on the client's balance at that moment, and a
// refund replayed hours later would hand back money against a balance the
// person never saw. Offline, the screens say so and send nothing.
//
// How refunds reach the phone: client_refunds is not on the phone's delta
// sync list and not in realtime. The screens that list money read it from the
// server when they open (statement, day book, returns list), the same way
// the statement already reads receipts and the cash book. The client's
// balance, which counts refunds on the server, arrives on the synced clients
// row as before. Offline, those reads fail and the screen says refunds could
// not be read; it never shows a refund-less figure as complete.
//
// Tests hand in a fake ([refundsApiProvider]).

import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mobile_app/core/auth/tenant_provider.dart';
import 'package:mobile_app/core/supabase/client.dart';
import 'package:mobile_app/features/refunds/data/client_refund.dart';

abstract class RefundsApi {
  Future<bool> isOnline();

  /// can_refund(): owner, platform admin, or a login allowed to edit Sales.
  Future<bool> canRefund();

  /// client_refund_limit: the most that may go back now ([returnValue] null)
  /// or on a return of that value not yet recorded.
  Future<double> refundLimit(String tenantId, String? clientId,
      {double? returnValue});

  /// clients.outstanding_balance now: owed (+) or advance (-). Null if gone.
  Future<double?> clientBalance(String tenantId, String clientId);

  /// process_sales_return. The refund keys are sent only when set, so a
  /// return kept as credit is the exact call the phone made before.
  Future<void> processReturn({
    required String id,
    required String tenantId,
    String? saleId,
    String? invoiceId,
    String? clientId,
    String? clientName,
    required List<Map<String, dynamic>> items,
    required double totalAmount,
    String? reason,
    required String date,
    double? refundAmount,
    String? refundMethod,
  });

  /// The return as the server has it (id, total_amount, date), or null.
  Future<Map<String, dynamic>?> returnRow(String tenantId, String returnId);

  /// One refund (live or deleted), or null.
  Future<ClientRefund?> refundRow(String tenantId, String refundId);

  /// refund_client_credit: "Pay back credit".
  Future<Map<String, dynamic>> refundCredit({
    required String id,
    required String tenantId,
    required String clientId,
    required double amount,
    required String method,
    required String date,
    String? notes,
  });

  /// delete_client_refund (owner only).
  Future<Map<String, dynamic>> deleteRefund(String tenantId, String refundId);

  /// Live refunds of one client, oldest first.
  Future<List<ClientRefund>> clientRefunds(String tenantId, String clientId);

  /// Live refunds dated [date].
  Future<List<ClientRefund>> refundsOn(String tenantId, String date);

  /// Live refunds made with returns, for the returns list.
  Future<List<ClientRefund>> returnRefunds(String tenantId);

  /// Live returns of one client (id, sale_id, invoice_id, total_amount, date,
  /// items, created_at), for the statement.
  Future<List<Map<String, dynamic>>> clientReturns(
      String tenantId, String clientId);
}

class SupabaseRefundsApi implements RefundsApi {
  static const _t = Duration(seconds: 15);

  @override
  Future<bool> isOnline() async =>
      (await Connectivity().checkConnectivity()) != ConnectivityResult.none;

  @override
  Future<bool> canRefund() async =>
      (await supabase.rpc('can_refund').timeout(_t)) == true;

  @override
  Future<double> refundLimit(String tenantId, String? clientId,
      {double? returnValue}) async {
    final r = await supabase.rpc('client_refund_limit', params: {
      'p_tenant_id': tenantId,
      'p_client_id': clientId,
      'p_return_value': returnValue,
    }).timeout(_t);
    return r is num ? r.toDouble() : double.tryParse('$r') ?? 0;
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
  Future<void> processReturn({
    required String id,
    required String tenantId,
    String? saleId,
    String? invoiceId,
    String? clientId,
    String? clientName,
    required List<Map<String, dynamic>> items,
    required double totalAmount,
    String? reason,
    required String date,
    double? refundAmount,
    String? refundMethod,
  }) async {
    // No timeout here, as before: the return writes stock and lines, and a
    // client-side timeout would only turn a slow success into "unclear".
    await supabase.rpc('process_sales_return', params: {
      'p_id': id,
      'p_tenant_id': tenantId,
      'p_sale_id': saleId,
      'p_invoice_id': invoiceId,
      'p_client_id': clientId,
      'p_client_name': clientName,
      'p_items': items,
      'p_total_amount': totalAmount,
      'p_reason': reason,
      'p_date': date,
      'p_refund_amount': ?refundAmount,
      'p_refund_method': ?refundMethod,
    });
  }

  @override
  Future<Map<String, dynamic>?> returnRow(String tenantId, String returnId) async =>
      await supabase
          .from('sales_returns')
          .select('id, total_amount, date, client_id, deleted_at')
          .eq('tenant_id', tenantId)
          .eq('id', returnId)
          .isFilter('deleted_at', null)
          .maybeSingle()
          .timeout(_t);

  @override
  Future<ClientRefund?> refundRow(String tenantId, String refundId) async {
    final r = await supabase
        .from('client_refunds')
        .select('${ClientRefund.columns}, deleted_at')
        .eq('tenant_id', tenantId)
        .eq('id', refundId)
        .maybeSingle()
        .timeout(_t);
    if (r == null || r['deleted_at'] != null) return null;
    return ClientRefund.fromMap(r);
  }

  @override
  Future<Map<String, dynamic>> refundCredit({
    required String id,
    required String tenantId,
    required String clientId,
    required double amount,
    required String method,
    required String date,
    String? notes,
  }) async {
    final r = await supabase.rpc('refund_client_credit', params: {
      'p_id': id,
      'p_tenant_id': tenantId,
      'p_client_id': clientId,
      'p_amount': amount,
      'p_method': method,
      'p_date': date,
      'p_notes': notes,
    }).timeout(_t);
    return r is Map ? Map<String, dynamic>.from(r) : <String, dynamic>{};
  }

  @override
  Future<Map<String, dynamic>> deleteRefund(String tenantId, String refundId) async {
    final r = await supabase.rpc('delete_client_refund', params: {
      'p_tenant_id': tenantId,
      'p_refund_id': refundId,
    }).timeout(_t);
    return r is Map ? Map<String, dynamic>.from(r) : <String, dynamic>{};
  }

  List<ClientRefund> _rows(dynamic rows) => (rows as List)
      .cast<Map<String, dynamic>>()
      .map(ClientRefund.fromMap)
      .toList();

  @override
  Future<List<ClientRefund>> clientRefunds(String tenantId, String clientId) async =>
      _rows(await supabase
          .from('client_refunds')
          .select(ClientRefund.columns)
          .eq('tenant_id', tenantId)
          .eq('client_id', clientId)
          .isFilter('deleted_at', null)
          .order('date', ascending: true)
          .limit(1000)
          .timeout(_t));

  @override
  Future<List<ClientRefund>> refundsOn(String tenantId, String date) async =>
      _rows(await supabase
          .from('client_refunds')
          .select(ClientRefund.columns)
          .eq('tenant_id', tenantId)
          .eq('date', date)
          .isFilter('deleted_at', null)
          .timeout(_t));

  @override
  Future<List<ClientRefund>> returnRefunds(String tenantId) async =>
      _rows(await supabase
          .from('client_refunds')
          .select(ClientRefund.columns)
          .eq('tenant_id', tenantId)
          .not('return_id', 'is', null)
          .isFilter('deleted_at', null)
          .order('created_at', ascending: false)
          .limit(500)
          .timeout(_t));

  @override
  Future<List<Map<String, dynamic>>> clientReturns(
          String tenantId, String clientId) async =>
      ((await supabase
              .from('sales_returns')
              .select('id, sale_id, invoice_id, total_amount, date, items, created_at')
              .eq('tenant_id', tenantId)
              .eq('client_id', clientId)
              .isFilter('deleted_at', null)
              .order('date', ascending: true)
              .limit(1000)
              .timeout(_t)) as List)
          .cast<Map<String, dynamic>>();
}

final refundsApiProvider = Provider<RefundsApi>((ref) => SupabaseRefundsApi());

/// What the statement needs about returns and refunds of one client, read
/// from the server when it opens. An error means "could not be read" (the
/// statement then says so), never "there are none".
typedef ClientMoneyBack = ({
  List<Map<String, dynamic>> returns,
  List<ClientRefund> refunds,
});

final clientMoneyBackProvider =
    FutureProvider.family<ClientMoneyBack, String>((ref, clientId) async {
  final ctx = await ref.watch(tenantContextProvider.future);
  if (ctx == null) return (returns: const <Map<String, dynamic>>[], refunds: const <ClientRefund>[]);
  final api = ref.read(refundsApiProvider);
  final r = await Future.wait<dynamic>([
    api.clientReturns(ctx.tenantId, clientId),
    api.clientRefunds(ctx.tenantId, clientId),
  ]);
  return (
    returns: r[0] as List<Map<String, dynamic>>,
    refunds: r[1] as List<ClientRefund>,
  );
});

/// Money paid back on each return, by return id (the returns list).
final returnRefundsProvider =
    FutureProvider.family<Map<String, List<ClientRefund>>, String>(
        (ref, tenantId) async {
  try {
    final rows = await ref.read(refundsApiProvider).returnRefunds(tenantId);
    final out = <String, List<ClientRefund>>{};
    for (final r in rows) {
      if (r.returnId == null) continue;
      (out[r.returnId!] ??= []).add(r);
    }
    return out;
  } catch (e) {
    debugPrint('[returnRefunds] could not read refunds: $e');
    rethrow;
  }
});
