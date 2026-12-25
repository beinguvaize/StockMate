import 'dart:convert';

import 'package:flutter/foundation.dart' show ValueListenable, ValueNotifier, debugPrint, visibleForTesting;
import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:mobile_app/core/sync/money_actions.dart' show isUnclearFailure, serverReason;
import 'package:mobile_app/features/inventory/data/repositories/product_repository.dart' show newAdjustOpId;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

/// The server was busy (a deadlock among the causes) and wrote nothing of this
/// call. PGRST001 has the same code, but there the connection broke while the
/// call ran, so it may have been written.
bool refusedBusy(Object e) =>
    classifyError(e).code == 'SRV-02' &&
    !(e is PostgrestException && e.code == 'PGRST001');

/// moved: on the van. already: an earlier try whose answer was lost had moved it,
/// nothing moved now. busy / refused: nothing moved. unsure: no answer came.
enum VanLine { moved, already, busy, refused, unsure }

typedef VanLineResult = ({VanLine line, String text});

/// The ids of moves the server has not answered yet, by shop, product, places and
/// quantity. They are kept on the phone too, so a load sent again after a lost answer
/// is made once even when the screen was left or the app was started again (p_op_id,
/// 20270276). [keepFor] after the last try the same numbers are a new load, not the old one again.
class OpenVanMoves {
  static const keepFor = Duration(hours: 12);
  static const _disk = 'open_van_moves_v1';

  /// Replaced only by tests.
  @visibleForTesting
  static DateTime Function() clock = DateTime.now;

  static Map<String, ({String id, DateTime at, String van})>? _moves;

  /// As after the app was started again.
  @visibleForTesting
  static void restart() {
    _moves = null;
    _onlyHere.clear();
    _notKept.value = false;
  }

  /// Replaced only by tests.
  @visibleForTesting
  static Future<bool> Function(String text) store = _store;
  static Future<bool> _store(String text) async =>
      (await SharedPreferences.getInstance()).setString(_disk, text);

  /// The open moves whose id is only in memory: the phone could not write them down.
  static final _onlyHere = <String>{};
  static final _notKept = ValueNotifier(false);

  /// True while such a move is open: closing the app would lose its id.
  static ValueListenable<bool> get notKept => _notKept;

  static Future<Map<String, ({String id, DateTime at, String van})>> _read() async {
    final had = _moves;
    if (had != null) return had;
    final moves = <String, ({String id, DateTime at, String van})>{};
    try {
      final kept = (await SharedPreferences.getInstance()).getString(_disk);
      for (final MapEntry(:key, :value) in (jsonDecode(kept ?? '{}') as Map).entries) {
        moves['$key'] = (id: value['id'] as String, at: DateTime.parse(value['at'] as String), van: '${value['van'] ?? ''}');
      }
    } catch (e) {
      debugPrint('[load-van] the kept moves could not be read: $e');
    }
    return _moves ??= moves;
  }

  static Future<bool> _write(Map<String, ({String id, DateTime at, String van})> moves) async {
    try {
      final text = jsonEncode({
        for (final MapEntry(:key, :value) in moves.entries)
          key: {'id': value.id, 'at': value.at.toIso8601String(), 'van': value.van}
      });
      if (await store(text)) return true;
      debugPrint('[load-van] the open moves were not kept on the phone');
    } catch (e) {
      debugPrint('[load-van] the open moves could not be kept on the phone: $e');
    }
    return false;
  }

  /// The id to send [key] with: the one not answered yet, or a new one, kept
  /// before it is sent. Every try starts [keepFor] again: its answer can be lost too.
  static Future<String> idFor(String key, {required String van}) async {
    final moves = await _read();
    moves.removeWhere((_, m) => clock().difference(m.at) >= keepFor);
    final id = moves[key]?.id ?? newAdjustOpId();
    moves[key] = (id: id, at: clock(), van: van);
    if (await _write(moves)) {
      _onlyHere.clear(); // every open move is written each time
    } else {
      _onlyHere.add(key);
    }
    _notKept.value = _onlyHere.isNotEmpty;
    return id;
  }

  /// An earlier try of [key] has no answer yet.
  static Future<bool> isOpen(String key) async {
    final m = (await _read())[key];
    return m != null && clock().difference(m.at) < keepFor;
  }

  /// The numbers of this product whose load onto [van] has no answer yet, for when
  /// the places could not be read.
  static Future<Set<int>> openNumbers(String van, {required String tenantId, required String productId}) async => {
        for (final MapEntry(:key, :value) in (await _read()).entries)
          if (value.van == van &&
              key.startsWith('$tenantId|$productId|') &&
              clock().difference(value.at) < keepFor)
            int.parse(key.split('|').last),
      };

  static Future<void> answered(String key) async {
    final moves = await _read();
    _onlyHere.remove(key);
    if (moves.remove(key) != null && await _write(moves)) _onlyHere.clear();
    _notKept.value = _onlyHere.isNotEmpty;
  }
}

/// One product from the warehouse to the van, in one server call: both places
/// change or neither does. (Until 20270276 this was three calls: out, in, and put
/// back; a lost answer could leave the goods in both places.)
Future<VanLineResult> moveOntoVan(
  Future<dynamic> Function(String fn, Map<String, dynamic> params) rpc, {
  required String productId,
  required String fromLocationId,
  required String toLocationId,
  required int quantity,
  required String tenantId,
  required String vehicleId,
}) async {
  final key = '$tenantId|$productId|$fromLocationId|$toLocationId|$quantity';
  final triedBefore = await OpenVanMoves.isOpen(key);
  try {
    final movedNow = await rpc('transfer_inventory_atomic', {
      'p_product_id': productId,
      'p_from_location_id': fromLocationId,
      'p_to_location_id': toLocationId,
      'p_qty': quantity,
      'p_tenant_id': tenantId,
      'p_note': 'Van load',
      'p_op_id': await OpenVanMoves.idFor(key, van: vehicleId),
    });
    await OpenVanMoves.answered(key);
    return (line: movedNow == false ? VanLine.already : VanLine.moved, text: '');
  } catch (e) {
    final line = refusedBusy(e)
        ? VanLine.busy
        : isUnclearFailure(e)
            ? VanLine.unsure
            : VanLine.refused;
    // Refused on its first try: nothing moved, so nothing is open. After an earlier
    // try without an answer the id stays: that one may have moved the goods.
    if (line != VanLine.unsure && !triedBefore) await OpenVanMoves.answered(key);
    return (line: line, text: serverReason(e));
  }
}

/// Shown while [OpenVanMoves.notKept].
const vanLoadNotKept = 'This phone could not save a note of this load. Keep the app open until the load is '
    'confirmed: if the app closes first, loading again could move the goods twice.';

/// What Load Van says after a load, one result per product. [units]: how many
/// units are on the van now that were not known to be before.
String vanLoadWords(List<VanLineResult> results, {required int units, required String vehicle}) {
  int count(VanLine l) => results.where((r) => r.line == l).length;
  String products(int n) => '$n product${n == 1 ? '' : 's'}';
  String it(int n) => n == 1 ? 'it' : 'them';
  final busy = count(VanLine.busy), refused = count(VanLine.refused);
  final unsure = count(VanLine.unsure), already = count(VanLine.already);
  String why(VanLine l) => results.firstWhere((r) => r.line == l).text;
  return [
    if (units > 0) 'Loaded $units units onto $vehicle.',
    if (already > 0)
      '${products(already)} had already moved on the first try and ${already == 1 ? 'was' : 'were'} not moved again.',
    if (busy > 0) '${products(busy)} did not move: the server was busy. Load ${it(busy)} again. (SRV-02)',
    if (refused > 0)
      '${products(refused)} did not move. (${why(VanLine.refused)})',
    if (unsure > 0)
      '${products(unsure)} could not be confirmed. Load the same number again: what already moved is not moved twice. (${why(VanLine.unsure)})',
  ].join(' ');
}
