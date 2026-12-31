// A stand-in for Supabase + connectivity, so "the shop has no internet" is a
// flag in a test rather than airplane mode on a phone.
//
// It models the parts of the server the offline design leans on:
//   • process_sale's replay guard: a p_id it has already recorded is a no-op;
//   • a refusal (stock, credit limit) answered as a PostgrestException;
//   • the nasty case: the server COMMITS, then the reply is lost (timeout).

import 'dart:async';
import 'dart:io';

import 'package:mobile_app/core/database/rpc_params.dart';
import 'package:mobile_app/core/database/sync_service.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

class FakeSyncTransport implements SyncTransport {
  bool online;
  FakeSyncTransport({this.online = false});

  final _changes = StreamController<bool>.broadcast();

  /// Every call that reached the "server", in order: 'rpc_name:p_id'.
  final calls = <String>[];

  /// p_id → rows the server holds (one per distinct sale, whatever the replays).
  final recorded = <String, Map<String, dynamic>>{};

  /// p_id → refusal message the server answers with.
  final refuse = <String, String>{};

  /// p_ids whose next call commits and then loses the reply.
  final commitThenTimeout = <String>{};

  final updates = <String>[];

  /// The server has confirm_upi_sale(p_id, p_amount) (20270313).
  bool confirmsUpi = false;

  /// ... and this login may use it (caller_may 'sales', 'edit').
  bool mayConfirm = true;

  /// How many times the phone asked for it.
  int askedConfirm = 0;

  /// Column writes applied to sales rows: id -> fields.
  final saleFields = <String, Map<String, dynamic>>{};

  /// Every adjust_inventory_atomic the server APPLIED. Without p_op_id there
  /// is no replay guard: a second delivery is a second adjustment.
  final adjustments = <Map<String, dynamic>>[];

  /// Every adjust_inventory_atomic that reached the server, applied or not.
  final adjustSends = <Map<String, dynamic>>[];

  /// processed_ops claims for adjust_inventory_atomic: `tenant:op id`.
  /// A call whose claim exists returns without writing (migration 20270105).
  final adjustOps = <String>{};

  /// Purchases the server holds. A second process_purchase with the same p_id
  /// dies on the primary key (23505), like the real table.
  final purchases = <String>{};

  /// Purchase id -> the tenant that owns it.
  final purchaseTenant = <String, String>{};

  /// settle_client_payment claims, keyed by p_id ONLY -- like the server's
  /// processed_ops (fn, op_id), which has no shop in its key. A second call
  /// with a claimed id answers {duplicate: true} and records nothing.
  final settled = <String>{};

  /// Every settle_client_payment that was actually APPLIED (not a duplicate).
  final settlements = <Map<String, dynamic>>[];

  /// What is still open on the client's part-paid CASH bills. Like the
  /// server, settle_client_payment puts money there first (raising those
  /// bills) and writes a client_payments row only for the rest.
  double openCashBills = 0;

  /// client_payments rows the SERVER wrote: id -> amount.
  final serverPaymentRows = <String, double>{};

  /// confirm_upi_sale: bill -> the amount sent.
  final confirmed = <String, num?>{};

  void goOnline() {
    online = true;
    _changes.add(true);
  }

  void goOffline() {
    online = false;
    _changes.add(false);
  }

  Future<void> _wire() async {
    if (!online) throw const SocketException('Failed host lookup (airplane mode)');
  }

  @override
  Future<bool> isOnline() async => online;

  @override
  Stream<bool> get onlineChanges => _changes.stream;

  @override
  Future<dynamic> rpc(String name, Map<String, dynamic> params) async {
    await _wire();
    final id = (params['p_id'] ?? params['p_product_id'] ?? '').toString();
    if (name == 'confirm_upi_sale' && id.isEmpty) {
      // the phone asking whether it is there
      askedConfirm++;
      throw PostgrestException(message: '-', code: !confirmsUpi ? 'PGRST202' : mayConfirm ? '22023' : '42501');
    }
    calls.add('$name:$id');
    if (name == 'confirm_upi_sale') {
      confirmed[id] = params['p_amount'] as num?;
      return null;
    }
    final msg = refuse[id];
    if (msg != null) {
      throw PostgrestException(message: msg, code: 'P0001');
    }
    if (name == 'adjust_inventory_atomic') {
      adjustSends.add(Map<String, dynamic>.from(params));
      final op = params['p_op_id'];
      if (op != null && !adjustOps.add('${params['p_tenant_id'] ?? ''}:$op')) {
        return null; // a resend: already applied once
      }
      adjustments.add(Map<String, dynamic>.from(params));
      if (commitThenTimeout.remove(id)) {
        throw TimeoutException('reply lost after commit');
      }
      return null;
    }
    if (name == 'settle_client_payment') {
      // Production's exact parameter list: one unknown name and PostgREST
      // finds no function at all.
      final unknown = unknownRpcParams(name, params);
      if (unknown.isNotEmpty) {
        throw PostgrestException(
            message: 'Could not find the function public.settle_client_payment '
                'with parameter(s) $unknown in the schema cache',
            code: 'PGRST202');
      }
      if (!settled.add(id)) {
        return {'duplicate': true, 'allocated': 0, 'unallocated': 0,
            'cash_sale_portion': 0, 'payment_row_amount': 0};
      }
      settlements.add(Map<String, dynamic>.from(params));
      final amt = ((params['p_amount'] ?? 0) as num).toDouble();
      final cash = amt < openCashBills ? amt : openCashBills;
      openCashBills -= cash;
      if (amt - cash > 0) serverPaymentRows[id] = amt - cash;
      if (commitThenTimeout.remove(id)) {
        throw TimeoutException('reply lost after commit');
      }
      return {'allocated': amt, 'unallocated': 0,
          'cash_sale_portion': cash, 'payment_row_amount': amt - cash};
    }
    if (name == 'process_purchase') {
      if (purchases.add(id)) {
        purchaseTenant[id] = (params['p_tenant_id'] ?? '').toString();
      } else {
        throw PostgrestException(
            message: 'duplicate key value violates unique constraint "purchases_pkey"',
            code: '23505');
      }
      if (commitThenTimeout.remove(id)) {
        throw TimeoutException('reply lost after commit');
      }
      return null;
    }
    // Replay guard: a sale that already exists returns without a second write.
    recorded.putIfAbsent(id, () => Map<String, dynamic>.from(params));
    if (commitThenTimeout.remove(id)) {
      throw TimeoutException('reply lost after commit');
    }
    return null;
  }

  @override
  Future<void> upsert(String table, Map<String, dynamic> row) async {
    await _wire();
    updates.add('upsert:$table:${row['id']}');
  }

  @override
  Future<void> update(String table, String id, Map<String, dynamic> fields) async {
    await _wire();
    // Like the real transport: an UPDATE that matches no row is refused.
    if (table == 'sales' && !recorded.containsKey(id)) throw ZeroRowsException(table, id);
    updates.add('update:$table:$id:${fields.keys.join(',')}');
    calls.add('update:$id');
    if (table == 'sales') saleFields.putIfAbsent(id, () => {}).addAll(fields);
  }

  @override
  Future<String?> rowTenant(String table, String id) async {
    await _wire();
    return purchaseTenant[id]; // null: not visible to this user
  }

  @override
  Future<void> softDelete(String table, String id) async {
    await _wire();
    updates.add('delete:$table:$id');
  }
}

Map<String, dynamic> saleParams(String id, {double total = 100, String method = 'CASH'}) => {
      'p_id': id,
      'p_shop_id': null,
      'p_items': [
        {'id': 'P1', 'quantity': 1, 'name': 'Salt', 'rate': total, 'taxRate': 0}
      ],
      'p_total_amount': total,
      'p_discount': 0,
      'p_payment_method': method,
      'p_payment_status': method == 'CREDIT' ? 'UNPAID' : 'PAID',
      'p_date': '2026-11-16',
      'p_user_id': 'U1',
      'p_location_id': null,
      'p_route_id': null,
      'p_tenant_id': 'T1',
      'p_delivery_method': 'PICKUP',
      'p_source_app': 'MOBILE',
    };
