import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:mobile_app/core/sync/money_actions.dart' show isUnclearFailure, serverReason;
import 'package:mobile_app/features/inventory/data/repositories/product_repository.dart' show newAdjustOpId;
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

/// The ids of moves the server has not answered yet, by product, places and
/// quantity. They outlive the screen, so a load sent again after a lost answer is
/// made once even when the screen was left (p_op_id, 20270276).
final Map<String, String> _openMoves = {};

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
}) async {
  final key = '$productId|$fromLocationId|$toLocationId|$quantity';
  try {
    final movedNow = await rpc('transfer_inventory_atomic', {
      'p_product_id': productId,
      'p_from_location_id': fromLocationId,
      'p_to_location_id': toLocationId,
      'p_qty': quantity,
      'p_tenant_id': tenantId,
      'p_note': 'Van load',
      'p_op_id': _openMoves.putIfAbsent(key, newAdjustOpId),
    });
    _openMoves.remove(key);
    return (line: movedNow == false ? VanLine.already : VanLine.moved, text: '');
  } catch (e) {
    // Refused: the server kept no trace of the id, so it can be used again.
    final line = refusedBusy(e)
        ? VanLine.busy
        : isUnclearFailure(e)
            ? VanLine.unsure
            : VanLine.refused;
    return (line: line, text: serverReason(e));
  }
}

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
