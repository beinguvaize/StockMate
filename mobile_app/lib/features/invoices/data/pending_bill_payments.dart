// "Record payment" attempts on a bill that the server has not
// confirmed. A lost reply leaves the phone not knowing whether the money was
// written, so the attempt (id, bill, amount, method, date) is kept here, not
// in the sheet: closing and reopening it, changing the amount and back, or
// restarting the app resends the SAME id, and the server records an id once.
//
// An entry goes only on a confirmed answer, a refusal of its first send, or
// after a bill check that says so on screen (found, not found, or over 30
// days old) or the person saying it was a different payment. Nothing is
// dropped silently: [forget] is called only from client_bill_payment.dart. Entries are kept by
// shop, not by cashier, and signing out does not touch them. Kept in memory and copied to shared preferences (which
// the app already uses); a storage failure is logged and memory still holds it.

import 'dart:convert';

import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:shared_preferences/shared_preferences.dart';

class PendingBillPayment {
  const PendingBillPayment({
    required this.id,
    required this.tenantId,
    required this.saleId,
    required this.savedAt,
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
  final String tenantId;
  final String saleId;

  /// When the attempt was first made (for the 30-day limit).
  final DateTime savedAt;
  final double amount;
  final String method;
  final String date;
  final String route;

  /// How long an attempt is resent without being asked (same id, its own
  /// date). After that, only the sheet session that sent it, or the person
  /// choosing it, may resend: a later payment must not go out misdated.
  static const freshFor = Duration(minutes: 10);

  bool sameAs(String r, double amt, String m) =>
      route == r && method == m && (amount - amt).abs() < 0.005;

  Map<String, dynamic> toJson() => {
        'id': id,
        'tenantId': tenantId,
        'saleId': saleId,
        'savedAt': savedAt.toIso8601String(),
        'amount': amount,
        'method': method,
        'date': date,
        'route': route,
      };

  static PendingBillPayment fromJson(Map<String, dynamic> j) =>
      PendingBillPayment(
        id: j['id'] as String,
        tenantId: j['tenantId'] as String? ?? '',
        saleId: j['saleId'] as String,
        savedAt: DateTime.tryParse('${j['savedAt']}') ?? DateTime.now(),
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

  static const keepFor = Duration(days: 30);

  /// Payments the sheet has said were already saved, so the same money is
  /// not taken twice by a second slide. Memory only.
  final _saidSaved =
      <({String saleId, double amount, String method, DateTime at})>[];

  static const askFor = Duration(minutes: 10);

  void saidSaved(String saleId, double amount, String method) => _saidSaved
      .add((saleId: saleId, amount: amount, method: method, at: clock()));

  /// True when this amount and method on this bill was said to be saved since
  /// [sheetOpened], or within [askFor].
  bool wasSaidSaved(
          String saleId, double amount, String method, DateTime sheetOpened) =>
      _saidSaved.any((s) =>
          s.saleId == saleId &&
          s.method == method &&
          (s.amount - amount).abs() < 0.005 &&
          (!s.at.isBefore(sheetOpened) || clock().difference(s.at) < askFor));

  /// Replaced only by tests.
  DateTime Function() clock = DateTime.now;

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

  Future<List<PendingBillPayment>> forBill(
      String tenantId, String saleId) async {
    await _load();
    return [
      for (final p in _items)
        if (p.tenantId == tenantId && p.saleId == saleId) p
    ];
  }

  Future<void> add(PendingBillPayment p) async {
    await _load();
    _items.add(p);
    await _save();
  }

  /// Gone from memory at once (so a caller can show its words in the same
  /// frame), then from disk. Only for an id already read or added here.
  Future<void> forget(String id) {
    _items.removeWhere((p) => p.id == id);
    return _save();
  }

  /// As after an app restart: memory is gone, the saved copy is not.
  @visibleForTesting
  void forgetMemory() {
    _items.clear();
    _saidSaved.clear();
    _loaded = false;
  }
}
