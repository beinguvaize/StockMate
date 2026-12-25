import 'package:mobile_app/core/errors/error_codes.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show PostgrestException;

/// The server was busy (a deadlock among the causes) and wrote nothing of this
/// call. PGRST001 has the same code, but there the connection broke while the
/// call ran, so it may have been written.
bool refusedBusy(Object e) =>
    classifyError(e).code == 'SRV-02' &&
    !(e is PostgrestException && e.code == 'PGRST001');

/// What Load Van says when products did not move. [errors]: one per product.
/// `clean` is true when the server was only busy and nothing of it moved.
String vanLoadFailureWords(List<({bool clean, String text})> errors) {
  final n = errors.length;
  final products = '$n product${n == 1 ? '' : 's'}';
  if (errors.every((e) => e.clean)) {
    return '$products did not move: the server was busy. Load ${n == 1 ? 'it' : 'them'} again. (SRV-02)';
  }
  final first = errors.firstWhere((e) => !e.clean).text;
  return '$products may not have moved. Check the van stock before loading again. ($first)';
}
