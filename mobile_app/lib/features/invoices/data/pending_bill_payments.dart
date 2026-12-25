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
    this.notes,
    this.bills = const [],
  });

  /// settle_client_payment: [id] is the receipt's own id.
  static const receiptRoute = 'receipt';

  /// settle_sale_payment: [id] is the op id (p_op_id).
  static const saleRoute = 'sale';

  /// A payment from a client, no one bill's (open_collections.dart): [saleId]
  /// names the client, [id] is the receipt's own id.
  static const collectionRoute = 'collection';

  final String id;
  final String tenantId;
  final String saleId;

  /// When the attempt was first made (for the 30-day limit).
  final DateTime savedAt;
  final double amount;
  final String method;
  final String date;
  final String route;

  /// Of a collection: sent again as they were the first time.
  final String? notes;
  final List<String> bills;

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
        if (notes != null) 'notes': notes,
        if (bills.isNotEmpty) 'bills': bills,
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
        notes: j['notes'] as String?,
        bills: [for (final b in j['bills'] as List? ?? const []) '$b'],
      );
}

/// "That payment was already saved", as the sheet told the cashier.
class SavedReport {
  const SavedReport(
      this.tenantId, this.saleId, this.amount, this.method, this.at);

  final String tenantId;
  final String saleId;
  final double amount;
  final String method;
  final DateTime at;

  bool matches(String tenant, String sale, double amt, String m) =>
      tenantId == tenant &&
      saleId == sale &&
      method == m &&
      (amount - amt).abs() < 0.005;

  Map<String, dynamic> toJson() => {
        'tenantId': tenantId,
        'saleId': saleId,
        'amount': amount,
        'method': method,
        'at': at.toIso8601String(),
      };

  static SavedReport fromJson(Map<String, dynamic> j) => SavedReport(
        j['tenantId'] as String,
        j['saleId'] as String,
        (j['amount'] as num).toDouble(),
        j['method'] as String,
        DateTime.parse(j['at'] as String),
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
  /// not taken twice by a second slide. On disk like the attempts, by shop
  /// and bill, for [askFor].
  final _said = <SavedReport>[];

  static const _saidKey = 'said_saved_bill_payments_v1';
  static const askFor = Duration(hours: 24);

  bool _current(SavedReport s) => clock().difference(s.at) < askFor;

  /// Only after the bill's attempts have been read or added (so loaded).
  void saidSaved(
      String tenantId, String saleId, double amount, String method) {
    _said
      ..removeWhere(
          (s) => !_current(s) || s.matches(tenantId, saleId, amount, method))
      ..add(SavedReport(tenantId, saleId, amount, method, clock()));
    _save();
  }

  /// When this amount and method on this bill was last said to be saved,
  /// within [askFor]; null when it was not.
  DateTime? saidSavedAt(
      String tenantId, String saleId, double amount, String method) {
    for (final s in _said) {
      if (s.matches(tenantId, saleId, amount, method) && _current(s)) {
        return s.at;
      }
    }
    return null;
  }

  /// The person answered "record another": that report is done with.
  Future<void> answeredAnother(
      String tenantId, String saleId, double amount, String method) {
    _said.removeWhere((s) => s.matches(tenantId, saleId, amount, method));
    return _save();
  }

  /// Replaced only by tests.
  DateTime Function() clock = DateTime.now;

  /// Said on the sheet for a day after a saved list turns out unreadable.
  static const damagedLine =
      'Saved payment notes on this phone could not be read. Check this '
      'bill\'s paid amount before recording.';
  static const _damagedAtKey = 'bill_payment_notes_damaged_at';

  /// Keys whose damaged value could not be set aside: never written over.
  final _keep = <String>{};
  DateTime? _damagedAt;

  Future<String?> warning() async {
    await _load();
    final at = _damagedAt;
    return at != null && clock().difference(at) < askFor ? damagedLine : null;
  }

  Future<void> _load() async {
    if (_loaded) return;
    final SharedPreferences prefs;
    try {
      prefs = await SharedPreferences.getInstance();
    } catch (e) {
      debugPrint('[pending payment] could not open the saved notes: $e');
      return;
    }
    // Each list on its own, the unconfirmed attempts first: damage in one
    // never loses the other.
    await _read(prefs, _key, (j) {
      final p = PendingBillPayment.fromJson(j);
      if (!_items.any((e) => e.id == p.id)) _items.add(p);
    });
    await _read(prefs, _saidKey, (j) {
      final r = SavedReport.fromJson(j);
      if (_current(r)) _said.add(r);
    });
    final at = prefs.get(_damagedAtKey);
    if (at is String) _damagedAt = DateTime.tryParse(at) ?? _damagedAt;
    _loaded = true;
  }

  /// Reads the list under [key], entry by entry. Anything that cannot be read
  /// is logged and the whole saved value is kept under `<key>.damaged`.
  Future<void> _read(SharedPreferences prefs, String key,
      void Function(Map<String, dynamic>) add) async {
    final value = prefs.get(key);
    if (value == null) return;
    Object? failure;
    try {
      for (final j in jsonDecode(value as String) as List) {
        try {
          add(Map<String, dynamic>.from(j as Map));
        } catch (e) {
          failure = e;
        }
      }
    } catch (e) {
      failure = e;
    }
    if (failure == null) return;
    debugPrint('[pending payment] $key could not be read: $failure');
    _damagedAt = clock();
    try {
      var aside = '$key.damaged';
      if (prefs.get(aside) != null) {
        aside = '$aside.${clock().millisecondsSinceEpoch}';
      }
      if (!await prefs.setString(aside, '$value')) _keep.add(key);
      await prefs.setString(_damagedAtKey, _damagedAt!.toIso8601String());
    } catch (e) {
      _keep.add(key);
      debugPrint('[pending payment] could not set $key aside: $e');
    }
  }

  Future<void> _save() async {
    // Taken now, so what is written is the list as it is at this call.
    final items = jsonEncode([for (final p in _items) p.toJson()]);
    final said = jsonEncode(
        [for (final r in _said) if (_current(r)) r.toJson()]);
    try {
      final prefs = await SharedPreferences.getInstance();
      // Both started before either is awaited, so neither waits on the other.
      final written = await Future.wait([
        if (!_keep.contains(_key)) prefs.setString(_key, items),
        if (!_keep.contains(_saidKey)) prefs.setString(_saidKey, said),
      ]);
      if (written.contains(false)) {
        debugPrint('[pending payment] attempts were not saved to disk');
      }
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
    _said.clear();
    _keep.clear();
    _damagedAt = null;
    _loaded = false;
  }
}
