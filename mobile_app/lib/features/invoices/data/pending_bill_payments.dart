// "Record payment" attempts on a bill that the server has not
// confirmed. A lost reply leaves the phone not knowing whether the money was
// written, so the attempt (id, bill, amount, method, date) is kept here, not
// in the sheet: closing and reopening it, changing the amount and back, or
// restarting the app resends the SAME id, and the server records an id once.
//
// An entry goes only on a confirmed answer, a refusal, or when the receipt is
// found on the server. Kept in memory and copied to shared preferences (which
// the app already uses); a storage failure is logged and memory still holds it.

import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

class PendingBillPayment {
  const PendingBillPayment({
    required this.id,
    required this.saleId,
    required this.amount,
    required this.method,
    required this.date,
    this.route = receiptRoute,
  });

  /// settle_client_payment: [id] is the receipt's own id.
  static const receiptRoute = 'receipt';

  /// settle_sale_payment: [id] is the op id (p_op_id).
  static const saleRoute = 'sale';

  final String id;
  final String saleId;
  final double amount;
  final String method;
  final String date;
  final String route;

  bool sameAs(String r, double amt, String m) =>
      route == r && method == m && (amount - amt).abs() < 0.005;

  Map<String, dynamic> toJson() => {
        'id': id,
        'saleId': saleId,
        'amount': amount,
        'method': method,
        'date': date,
        'route': route,
      };

  static PendingBillPayment fromJson(Map<String, dynamic> j) =>
      PendingBillPayment(
        id: j['id'] as String,
        saleId: j['saleId'] as String,
        amount: (j['amount'] as num).toDouble(),
        method: j['method'] as String,
        date: j['date'] as String,
        route: j['route'] as String? ?? receiptRoute,
      );
}

class PendingBillPayments {
  PendingBillPayments._();
  static final instance = PendingBillPayments._();

  static const _key = 'pending_bill_payments_v1';
  final _items = <PendingBillPayment>[];
  bool _loaded = false;

  Future<void> _load() async {
    if (_loaded) return;
    try {
      final raw = (await SharedPreferences.getInstance()).getString(_key);
      if (raw != null) {
        for (final j in (jsonDecode(raw) as List)) {
          final p = PendingBillPayment.fromJson(Map<String, dynamic>.from(j));
          if (!_items.any((e) => e.id == p.id)) _items.add(p);
        }
      }
      _loaded = true;
    } catch (e) {
      debugPrint('[pending payment] could not read the saved attempts: $e');
    }
  }

  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final ok = await prefs.setString(
          _key, jsonEncode([for (final p in _items) p.toJson()]));
      if (!ok) debugPrint('[pending payment] attempts were not saved to disk');
    } catch (e) {
      debugPrint('[pending payment] could not save the attempts: $e');
    }
  }

  Future<List<PendingBillPayment>> forBill(String saleId) async {
    await _load();
    return [for (final p in _items) if (p.saleId == saleId) p];
  }

  Future<void> add(PendingBillPayment p) async {
    await _load();
    _items.add(p);
    await _save();
  }

  Future<void> remove(String id) async {
    await _load();
    _items.removeWhere((p) => p.id == id);
    await _save();
  }

  /// As after an app restart: memory is gone, the saved copy is not.
  @visibleForTesting
  void forgetMemory() {
    _items.clear();
    _loaded = false;
  }
}
